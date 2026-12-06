#!/bin/sh
# Statistics and query log of adblock-lean-plus. Optional, off by default; everything is kept in RAM (/tmp), nothing
# is written to flash except the setting itself; a reboot starts the statistics again.
# How: dnsmasq logs every query (log-queries=extra) to a file in its run directory, set in its conf-dir (not with
# uci: the init script would bind-mount that one file into the jail, so a renamed file would stay open). Every 10 s
# the collector renames that file, asks procd to send dnsmasq SIGUSR2 (it opens a new file) and parses the renamed
# one with abl-stats-parse.awk (BusyBox awk). Records go into segments of 512 KB, 12 of them (6 MB) on routers with
# 512 MB of RAM or more, 4 (2 MB) on smaller ones; the oldest is dropped.
# Modes: counts = hourly counters and top lists only; log = also the query log (who asked for which name).
# usage: sh abl-stats.sh status | on counts|log | off | run | boot | unload | page all|blocked|allowed <page> [search]
#        | summary
# (the procd service /etc/init.d/adblock-lean-stats runs 'boot' at its start, 'run' as its process, 'unload' at stop)

CFG_DIR="${ABL_CFG_DIR:-/etc/adblock-lean}"
MODE_FILE="${CFG_DIR}/stats"
D="${STATS_DIR:-/tmp/abl-stats}"
RUN="${STATS_RUN_DIR:-/var/run/dnsmasq}"
QLOG="${RUN}/abl-q.log"
CONF_NAME=adblock-lean-plus-stats.conf # not abl-*: adblock-lean manages those
LIB="${STATS_LIB:-/usr/lib/adblock-lean}"
AWKF="${LIB}/abl-stats-parse.awk"
AWK="${STATS_AWK:-busybox awk}" # ~2 MB per run instead of gawk's ~6 MB
SVC="${STATS_SVC:-/etc/init.d/adblock-lean-stats}"
LEASES="${STATS_LEASES:-/tmp/dhcp.leases}"
LOCK="${STATS_LOCK:-/tmp/abl-stats-switch.pid}"
INT="${STATS_INT:-10}"
SEG="${STATS_SEG:-524288}"
MAXLOG="${STATS_MAXLOG:-4194304}" # the raw log this big means nobody reads it: logging is turned off
ROWS=50

say() { echo "$*"; }
die() { echo "ERROR: $*"; exit 1; }
# replaceable for tests
signal() { ubus call service signal "{\"name\":\"dnsmasq\",\"signal\":$1}" >/dev/null 2>&1; }
dnsmasq_restart() { /etc/init.d/dnsmasq restart >/dev/null 2>&1; }
dnsmasq_running() { pidof dnsmasq >/dev/null 2>&1; }
dns_check() { # dnsmasq answers (localhost is answered by dnsmasq itself), about 30 s at most
	local i=0
	while [ "${i}" -lt 15 ]; do
		nslookup -type=a localhost 127.0.0.1 >/dev/null 2>&1 && return 0
		sleep 2; i=$((i+1))
	done
	return 1
}
SIGNAL="${STATS_SIGNAL:-signal}" RESTART="${STATS_RESTART:-dnsmasq_restart}" RUNNING="${STATS_RUNNING:-dnsmasq_running}"
DNS_CHECK="${STATS_DNS_CHECK:-dns_check}" LOGGER="${STATS_LOGGER:-logger -t adblock-lean-stats}"

mode() { sed -n 's/^mode=//p' "${MODE_FILE}" 2>/dev/null; }
size() { { wc -c < "$1"; } 2>/dev/null || echo 0; } # a missing file: 0, and no error in the syslog
lines() { { wc -l < "$1"; } 2>/dev/null || echo 0; }

# dnsmasq conf-dirs of the blockset with the lowest id; else the only /tmp/dnsmasq*.d
conf_dirs() {
	local cfg dirs
	[ -z "${STATS_CONF_DIRS}" ] || { echo "${STATS_CONF_DIRS}"; return 0; }
	cfg="$(ls "${CFG_DIR}"/blockset-*.conf 2>/dev/null | sed -n 's|.*/blockset-\(.*\)\.conf$|\1 &|p' | sort -n | head -n1 | cut -d' ' -f2-)"
	dirs="$(sed -n 's/^[[:space:]]*dnsmasq_conf_dirs="\([^"]*\)".*/\1/p' "${cfg}" 2>/dev/null)"
	[ -n "${dirs}" ] || dirs="$(ls -d /tmp/dnsmasq*.d 2>/dev/null)"
	[ -n "${dirs}" ] && [ "$(echo "${dirs}" | wc -w)" = 1 ] || return 1
	echo "${dirs}"
}
conf_text() { printf 'log-queries=extra\nlog-facility=%s\nlog-async=50\n' "${QLOG}"; }
# write the conf file into the conf-dirs; 0 if anything changed
load_conf() {
	local dirs d changed=1
	dirs="$(conf_dirs)" || return 2
	for d in ${dirs}; do
		[ "$(cat "${d}/${CONF_NAME}" 2>/dev/null)" = "$(conf_text)" ] && continue
		mkdir -p "${d}" && conf_text > "${d}/${CONF_NAME}" && changed=0
	done
	return "${changed}"
}
# remove it from every conf-dir; 0 if anything was removed
unload_conf() {
	local f removed=1
	for f in $( { conf_dirs; ls -d /tmp/dnsmasq*.d 2>/dev/null; } | tr ' ' '\n' | sort -u); do
		[ -e "${f}/${CONF_NAME}" ] && rm -f "${f}/${CONF_NAME}" && removed=0
	done
	return "${removed}"
}
conf_loaded() {
	local d dirs
	dirs="$(conf_dirs)" || return 1
	for d in ${dirs}; do [ -e "${d}/${CONF_NAME}" ] || return 1; done
	return 0
}
# another log-facility or log-async for dnsmasq (uci, another conf-dir file, the generated config): dnsmasq refuses
# to start with two ("illegal repeated keyword"). Prints where.
conflict() {
	local f
	${STATS_UCI:-uci} -q show dhcp 2>/dev/null | grep -q "^dhcp\.[^.]*\.logfacility=" && { echo "uci dhcp logfacility"; return 0; }
	for f in ${STATS_DNSMASQ_FILES:-/tmp/dnsmasq*.d/* /var/etc/dnsmasq.conf.*}; do
		[ -f "${f}" ] && [ "${f##*/}" != "${CONF_NAME}" ] || continue
		case "${f##*/}" in abl-*) continue ;; esac # adblock-lean's blocklists: large, and never this
		grep -q -e '^log-facility' -e '^log-async' -e '^--log-facility' "${f}" 2>/dev/null && { echo "${f}"; return 0; }
	done
	return 1
}
segs_max() { # segments kept: 12 (6 MB) from 512 MB of RAM, 4 (2 MB) below
	[ -z "${STATS_SEGS}" ] || { echo "${STATS_SEGS}"; return; }
	[ "$(sed -n 's/^MemTotal:[[:space:]]*\([0-9]*\).*/\1/p' /proc/meminfo)" -ge 450000 ] 2>/dev/null && echo 12 || echo 4
}

## the collector (procd runs it; it is restarted whenever it ends)

# one round; returns 1 when logging had to be turned off
collect_once() {
	local ok try i norec=0 n last
	[ "$(mode)" = log ] || norec=1
	# a log dnsmasq did not reopen last time (it still writes to it): back under its name, rotated as usual
	[ -e "${RUN}/abl-q.1" ] && [ ! -e "${QLOG}" ] && mv "${RUN}/abl-q.1" "${QLOG}"
	# nobody can read a log this big: stop logging rather than fill the RAM
	if [ "$(size "${QLOG}")" -ge "${MAXLOG}" ] || [ "$(size "${RUN}/abl-q.1")" -ge "${MAXLOG}" ]; then
		safety_stop "the query log grew over $((MAXLOG / 1048576)) MB: dnsmasq did not open a new file"
		return 1
	fi
	# no log file (deleted, or dnsmasq just started): make dnsmasq open it, else it writes to a deleted file
	[ -e "${QLOG}" ] || ${SIGNAL} 12
	if [ -s "${QLOG}" ]; then
		mv "${QLOG}" "${RUN}/abl-q.1"
		ok=0
		for try in 1 2; do
			${SIGNAL} 12 || echo "$(date) signal failed" >> "${D}/collect.log"
			i=0; while [ "${i}" -lt 3 ] && [ ! -e "${QLOG}" ]; do sleep 1; i=$((i+1)); done # BusyBox: whole seconds
			[ -e "${QLOG}" ] && { ok=1; break; }
		done
		[ -n "${STATS_NOWAIT}" ] || sleep 1 # lines already queued for the old file
		${AWK} -v D="${D}" -v LDOM="${LDOM}" -v NOREC="${norec}" -f "${AWKF}" "${RUN}/abl-q.1" 2>> "${D}/collect.log"
		if [ "${ok}" = 1 ]; then rm -f "${RUN}/abl-q.1"
		else # dnsmasq did not reopen: it keeps writing to abl-q.1; empty it so that RAM stays bounded, and say so
			: > "${RUN}/abl-q.1"; echo "$(date) dnsmasq did not reopen its log" >> "${D}/collect.log"
		fi
	fi
	# segments: r.cur becomes seg/<number> at SEG bytes; the oldest beyond the limit are dropped
	# (a switch to counts may remove seg/ while a round runs: errors here are not worth a syslog line)
	if [ "$(size "${D}/r.cur")" -ge "${SEG}" ]; then
		mkdir -p "${D}/seg"
		last="$(ls "${D}/seg" 2>/dev/null | tail -n1)"
		n=$(( $(echo "${last:-0}" | sed 's/^0*//;s/^$/0/') + 1 ))
		mv "${D}/r.cur" "${D}/seg/$(printf %010d "${n}")" 2>/dev/null ||
			[ ! -e "${D}/r.cur" ] || echo "$(date) segment move failed" >> "${D}/collect.log"
	fi
	if [ -d "${D}/seg" ]; then
		n=$(( $(ls "${D}/seg" 2>/dev/null | wc -l) - $(segs_max) + 1 ))
		[ "${n}" -le 0 ] || ls "${D}/seg" 2>/dev/null | head -n "${n}" | sed "s|^|${D}/seg/|" | xargs rm -f
	fi
	[ "${norec}" = 0 ] || rm -rf "${D}/r.cur" "${D}/seg" # counts only: no records kept
	# the per-server answer time (SIGUSR1): every hour, and every 5 min while a page asks for it
	n=$(( $(date +%s) - $(date -r "${D}/upstream" +%s 2>/dev/null || echo 0) ))
	if [ "${n}" -ge 3600 ] || { [ "${n}" -ge 300 ] && [ -n "$(find "${D}/want-lat" -mmin -3 2>/dev/null)" ]; }; then
		${SIGNAL} 10; touch "${D}/upstream"
	fi
	# kept small: 7 days of hourly top lists, counters and answer times
	[ "$(lines "${D}/tops")" -le 12000 ] || { tail -n 10080 "${D}/tops" > "${D}/tops.t"; mv "${D}/tops.t" "${D}/tops"; }
	[ "$(lines "${D}/hours")" -le 200 ] || { tail -n 168 "${D}/hours" > "${D}/hours.t"; mv "${D}/hours.t" "${D}/hours"; }
	[ "$(lines "${D}/upstream.hist")" -le 3000 ] || { tail -n 2000 "${D}/upstream.hist" > "${D}/u.t"; mv "${D}/u.t" "${D}/upstream.hist"; }
	[ "$(lines "${D}/collect.log")" -le 200 ] || { tail -n 100 "${D}/collect.log" > "${D}/c.t"; mv "${D}/c.t" "${D}/collect.log"; }
	return 0
}
safety_stop() {
	unload_conf; ${RESTART}
	rm -f "${RUN}"/abl-q.*
	mkdir -p "${D}"; echo "$(date +%s) $1" > "${D}/STOPPED"
	${LOGGER} -p user.warn "statistics stopped: $1"
}
# not collecting (stopped, or our conf file is not where it should be): dnsmasq must not log to nobody
not_collecting() {
	local c
	if [ ! -f "${D}/STOPPED" ] && [ -n "$(mode)" ]; then
		# the file was removed or the conf-dir changed: back where it belongs (dnsmasq restarted only if needed)
		c="$(conflict)" && { safety_stop "dnsmasq has another log setting (${c})"; return; }
		if unload_conf; then ${RESTART}; fi
		if load_conf && ${RUNNING}; then ${RESTART}; fi
		return
	fi
	# stopped: a conf file left anywhere comes out, and so does any log
	if unload_conf; then ${RESTART}; fi
	rm -f "${RUN}"/abl-q.*
}
collector() {
	mkdir -p "${D}" || die "can not create ${D}"
	LDOM="$(uci -q get dhcp.@dnsmasq[0].domain)"; LDOM="${LDOM:-lan}"; r=0
	while :; do
		# stopped for safety: wait for 'off' (or 'on' again); procd would only start this again
		if [ -f "${D}/STOPPED" ] || ! conf_loaded; then not_collecting; sleep 60; continue; fi
		# a log setting added elsewhere (LuCI: DHCP and DNS -> Log facility) breaks the next dnsmasq start
		# (once a minute: it reads the other files in the conf-dir)
		r=$((r + 1))
		[ $((r % 6)) != 1 ] || { c="$(conflict)" && { safety_stop "dnsmasq has another log setting (${c})"; continue; }; }
		collect_once || continue
		sleep "${INT}"
	done
}

## switching

lock() { # mkdir is atomic; the pid file is what the LuCI backend looks at
	local p
	p="$(cat "${LOCK}" 2>/dev/null)"
	[ -n "${p}" ] && [ "${p}" != $$ ] && kill -0 "${p}" 2>/dev/null && die "the statistics switch is already running"
	if ! mkdir "${LOCK}.d" 2>/dev/null; then
		# a lock left by a switch that is gone: taken over once; a switch starting right now wins the mkdir
		rm -rf "${LOCK}.d"; mkdir "${LOCK}.d" 2>/dev/null || die "the statistics switch is already running"
	fi
	echo $$ > "${LOCK}"; trap 'rm -rf "${LOCK}" "${LOCK}.d"' EXIT
}
on() {
	local m="$1" was c
	case "${m}" in counts|log) ;; *) die "mode must be counts or log" ;; esac
	lock
	conf_dirs >/dev/null || die "could not find the dnsmasq conf-dir (several dnsmasq instances are not supported)"
	c="$(conflict)" && die "dnsmasq already has a log setting (${c}): remove it first (dnsmasq accepts only one)"
	was="$(mode)"
	mkdir -p "${CFG_DIR}" && echo "mode=${m}" > "${MODE_FILE}" || die "can not write ${MODE_FILE}"
	[ "${m}" = log ] || rm -rf "${D}/r.cur" "${D}/seg"
	rm -f "${D}/STOPPED"
	if load_conf; then
		${RESTART}
		if ! ${DNS_CHECK}; then
			# DNS must work: put everything back as it was
			unload_conf; ${RESTART}; ${DNS_CHECK}
			if [ -n "${was}" ]; then echo "mode=${was}" > "${MODE_FILE}"; else rm -f "${MODE_FILE}"; fi
			die "dnsmasq did not answer with the query log on: statistics left off"
		fi
	fi
	${SVC} enable && ${SVC} start || die "could not start ${SVC}"
	say "statistics on (${m})"
}
off() {
	lock
	${SVC} stop; ${SVC} disable
	# 'stop' unloads; again here in case the service was gone
	! unload_conf || ${RESTART}
	rm -f "${MODE_FILE}" "${RUN}"/abl-q.*; rm -rf "${D}"
	${DNS_CHECK} || say "WARNING: dnsmasq does not answer"
	say "statistics off"
}
# service start: the conf file into the conf-dirs; at boot that is before dnsmasq starts (START=18), later dnsmasq
# has to restart to read it
boot() {
	local c
	[ -n "$(mode)" ] || return 0
	[ -f "${D}/STOPPED" ] && return 0
	# with a second log setting dnsmasq would not start at all: leave the query log off
	if c="$(conflict)"; then
		unload_conf; mkdir -p "${D}"; echo "$(date +%s) dnsmasq has another log setting (${c})" > "${D}/STOPPED"
		${LOGGER} -p user.warn "statistics not started: dnsmasq has another log setting (${c})"
		return 0
	fi
	if load_conf && ${RUNNING}; then ${RESTART}; fi
	return 0
}
# service stop: logging off (else dnsmasq keeps writing a file nobody reads)
unload() {
	if unload_conf && ${RUNNING}; then ${RESTART}; fi
	rm -f "${RUN}"/abl-q.*
}

status() {
	local m stopped
	m="$(mode)"
	echo "mode=${m:-off}"
	echo "loaded=$(conf_loaded && echo 1 || echo 0)"
	stopped="$(cut -d' ' -f2- "${D}/STOPPED" 2>/dev/null)"
	echo "stopped=${stopped}"
	echo "switching=$(p="$(cat "${LOCK}" 2>/dev/null)"; [ -n "${p}" ] && kill -0 "${p}" 2>/dev/null && echo 1 || echo 0)"
	echo "data_kb=$(du -sk "${D}" 2>/dev/null | cut -f1)"
	echo "log_kb=$(( ( $(size "${QLOG}") + $(size "${RUN}/abl-q.1") ) / 1024 ))"
	echo "lost=$(cat "${D}/lost" 2>/dev/null || echo 0)"
	echo "segs=$(segs_max)"
	echo "since=$(head -n1 "$(ls "${D}"/seg/* 2>/dev/null | head -n1)" 2>/dev/null | cut -f1)"
}

## reading, for the LuCI pages

# newest first: r.cur, then the segments from the newest
rec_files() {
	[ -f "${D}/r.cur" ] && echo "${D}/r.cur"
	ls -r "${D}"/seg/* 2>/dev/null
}
# page <all|blocked|allowed> <n> [search] [since]: 50 records, newest first, as
#   epoch TAB client TAB client name (- if none) TAB type TAB result TAB name
# then "span <oldest record> <records kept>" (what time the whole log covers) and "more 0|1" (are there older matches).
# search: part of the name, the client address or the client name; since: only records from that time (epoch) on
page() {
	local f="$1" p="$2" q="$3" s="${4:-0}" files oldest span
	case "${f}" in all|blocked|allowed) ;; *) die "filter: all, blocked or allowed" ;; esac
	case "${p}" in ''|*[!0-9]*) die "page: a number" ;; esac
	case "${q}" in *[!A-Za-z0-9._:-]*) die "search: letters, digits and . _ : - only" ;; esac
	case "${s}" in *[!0-9]*) die "since: a number" ;; esac
	files="$(rec_files)"
	[ -n "${files}" ] || { echo "more 0"; return 0; }
	# the oldest record: the first line of the last (oldest) file
	# shellcheck disable=SC2086
	for oldest in ${files}; do :; done
	# shellcheck disable=SC2086
	span="span $(head -n1 "${oldest}" 2>/dev/null | cut -f1) $(cat ${files} 2>/dev/null | wc -l)"
	# shellcheck disable=SC2086
	${AWK} -F '\t' -v f="${f}" -v p="${p}" -v q="${q}" -v s="${s}" -v sp="${span}" -v rows="${ROWS}" -v L="${LEASES}" '
		BEGIN { while ((getline l < L) > 0) { split(l, a, " "); if (a[4] != "*") host[a[3]] = a[4] }
			q = tolower(q); from = p * rows; to = from + rows }
		# each file is read oldest first: its matches are printed backwards when the next file starts
		FNR == 1 && NR > 1 { flush(); if (done) exit }
		$1 >= s + 0 && (f == "all" || (f == "blocked" ? $4 == "b" : $4 != "b")) &&
			(q == "" || index(tolower($5), q) || index($2, q) || index(tolower(host[$2]), q)) { buf[n++] = $0 }
		function flush(   i, a) {
			for (i = n - 1; i >= 0 && !done; i--) {
				if (got >= from && got < to) { split(buf[i], a, "\t"); print a[1] "\t" a[2] "\t" (host[a[2]] != "" ? host[a[2]] : "-") "\t" a[3] "\t" a[4] "\t" a[5] }
				if (++got > to) done = 1
			}
			n = 0
		}
		END { if (!done) flush(); if (sp ~ /^span [0-9]+ [0-9]+$/) print sp; print "more " (done ? 1 : 0) }' ${files}
}
# summary: the last 24 hours, for the LuCI pages; one item per line:
#   hour <epoch> <total> <blocked> <cached> <forwarded>      (also the current hour)
#   top_blocked <count> <name>      top 10 of the last 24 hours (merged hourly top 50: approximate)
#   top_client <count> <address> <name>      top 5
#   upstream <server> <ms> <sent> <failed>      the latest answer times; upstream_age <seconds>
#   upstream_hour <epoch> <ms>      the hourly mean of all servers
touch_lat() { [ -d "${D}" ] && touch "${D}/want-lat"; }
summary() {
	local now since files
	now=$(date +%s); since=$(( (now / 3600 - 23) * 3600 ))
	{ cat "${D}/hours" "${D}/hour" 2>/dev/null; } | ${AWK} -v s="${since}" '$1 >= s && NF >= 5 { print "hour", $1, $2, $3, $4, $5 }'
	# only files that exist: BusyBox awk stops at a missing one (tops appears after the first full hour)
	files="$(ls "${D}/tops" "${D}/htop" 2>/dev/null)"
	[ -z "${files}" ] || ${AWK} -v s="${since}" -v L="${LEASES}" '
		BEGIN { while ((getline l < L) > 0) { split(l, a, " "); if (a[4] != "*") host[a[3]] = a[4] } }
		FILENAME ~ /tops$/ && $1 >= s { if ($2 == "b") b[$4] += $3; else c[$4] += $3; next }
		FILENAME ~ /htop$/ { split($0, a, "\t"); if (a[1] == "b") b[a[2]] += a[3]; else c[a[2]] += a[3] }
		END {
			# count first: BusyBox sort -k2,2nr does not always sort by the second field
			for (n in b) print b[n], n | "sort -rn | head -n 10 | sed \"s/^/top_blocked /\""
			close("sort -rn | head -n 10 | sed \"s/^/top_blocked /\"")
			for (n in c) print c[n], n, (host[n] != "" ? host[n] : "-") | "sort -rn | head -n 5 | sed \"s/^/top_client /\""
		}' ${files}
	[ -s "${D}/upstream" ] && ${AWK} -v now="${now}" '{ print "upstream", $2, $3, $4, $5; t = $1 } END { print "upstream_age", now - t }' "${D}/upstream"
	${AWK} -v s="${since}" '$1 >= s && $4 > 0 { h = int($1 / 3600) * 3600; sum[h] += $3; k[h]++ }
		END { for (h in sum) print h, int(sum[h] / k[h] + .5) }' "${D}/upstream.hist" 2>/dev/null | sort -n | sed 's/^/upstream_hour /'
}

## native engine: the statistics are kept by the filter (abl-engine), not by a collector reading dnsmasq's query log.
# Active while the dnsmasq change of the native engine is applied (the saved upstream list exists).
ENGINE_BIN="${ABL_ENGINE_BIN:-/usr/libexec/adblock-lean/abl-engine}"
ENGINE_SOCK="${ABL_ENGINE_SOCK:-/var/run/abl-engine/ctl.sock}"
ENGINE_INIT="${ABL_ENGINE_INIT:-/etc/init.d/abl-engine}"
native() { [ -f "${CFG_DIR}/uci-servers.saved" ]; }
ctl() { "${ENGINE_BIN}" ctl "${ENGINE_SOCK}" "$@"; }
native_up() { local i=0; while [ "${i}" -lt 20 ]; do ctl status >/dev/null 2>&1 && return 0; sleep 1; i=$((i+1)); done; return 1; }
# the mode lives in the same file as without the engine; the filter reads it when it starts (init script)
# the dnsmasq query log of the collector must not stay on (nobody rotates it): off, and its service with it
native_cleanup() {
	! unload_conf || { ${RUNNING} && ${RESTART}; }
	rm -f "${RUN}"/abl-q.*
}
# the filter reads the mode when it starts: a failed restart puts the previous mode back and starts the filter with it,
# so that the mode on file is always the one the filter runs (the LuCI page and a backup read it)
native_restart() { # 1: previous content of the mode file ('' for none)
	if ${ENGINE_INIT} restart >/dev/null 2>&1 && native_up; then return 0; fi
	if [ -n "$1" ]; then printf '%s\n' "$1" > "${MODE_FILE}"; else rm -f "${MODE_FILE}"; fi
	if ${ENGINE_INIT} restart >/dev/null 2>&1 && native_up; then
		die "the filter did not come back with the new setting (see logread -e abl-engine); the previous setting is back"
	fi
	die "the filter is DOWN, also with the previous setting: DNS may not answer (see logread -e abl-engine; /etc/init.d/abl-engine restart)"
}
native_on() {
	local was
	case "$1" in counts|log) ;; *) die "mode must be counts or log" ;; esac
	lock
	native_cleanup; ( ${SVC} stop; ${SVC} disable ) >/dev/null 2>&1
	was="$(cat "${MODE_FILE}" 2>/dev/null)"
	mkdir -p "${CFG_DIR}" && echo "mode=$1" > "${MODE_FILE}" || die "can not write ${MODE_FILE}"
	native_restart "${was}"
	say "statistics on ($1)"
}
native_off() {
	local was
	lock
	native_cleanup; ( ${SVC} stop; ${SVC} disable ) >/dev/null 2>&1
	was="$(cat "${MODE_FILE}" 2>/dev/null)"
	rm -f "${MODE_FILE}"
	native_restart "${was}"
	say "statistics off"
}
if native; then
	case "$1" in
		status) ctl status || { echo "mode=$(mode)"; echo "loaded=0"; } ;;
		on) native_on "$2" ;;
		off) native_off ;;
		boot|unload) native_cleanup ;; # a collector from before the engine: its query log goes off
		run) native_cleanup; ( ${SVC} stop; ${SVC} disable ) >/dev/null 2>&1 & sleep 30 ;; # no collector (the service ends itself)
		once|idle) : ;;
		page) ctl page "$2" "$3" ${5:+"since=$5"} ${4:+"$4"} ;;
		summary) ctl summary ;;
		*) echo "usage: abl-stats.sh status | on counts|log | off | page all|blocked|allowed <n> [search] [since] | summary"; exit 1 ;;
	esac
	exit $?
fi

case "$1" in
	status) status ;;
	on) on "$2" ;;
	off) off ;;
	run) collector ;;
	once) mkdir -p "${D}"; LDOM=lan; collect_once ;; # one collector round (tests)
	idle) mkdir -p "${D}"; not_collecting ;; # what the collector does while not collecting (tests)
	boot) boot ;;
	unload) unload ;;
	page) page "$2" "$3" "$4" "$5" ;;
	summary) touch_lat; summary ;;
	*) echo "usage: abl-stats.sh status | on counts|log | off | run | boot | unload | page all|blocked|allowed <n> [search] [since] | summary"; exit 1 ;;
esac
