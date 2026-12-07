#!/bin/sh
# Statistics and query log of adblock-lean-plus. Optional, off by default; they are kept by the DNS filter (abl-engine) in
# RAM, only the setting is written to flash; a restart of the filter starts them again.
# Modes: counts = hourly counters and top lists only; log = also the query log (who asked for which name).
# usage: sh abl-stats.sh status | on counts|log | off | page all|blocked|allowed <page> [search] [since] | summary

CFG_DIR="${ABL_CFG_DIR:-/etc/adblock-lean}"
MODE_FILE="${CFG_DIR}/stats"
LOCK="${STATS_LOCK:-/tmp/abl-stats-switch.pid}"
ENGINE_BIN="${ABL_ENGINE_BIN:-/usr/libexec/adblock-lean/abl-engine}"
ENGINE_SOCK="${ABL_ENGINE_SOCK:-/var/run/abl-engine/ctl.sock}"
ENGINE_INIT="${ABL_ENGINE_INIT:-/etc/init.d/abl-engine}"

say() { echo "$*"; }
die() { echo "ERROR: $*"; exit 1; }
mode() { sed -n 's/^mode=//p' "${MODE_FILE}" 2>/dev/null; }
ctl() { "${ENGINE_BIN}" ctl "${ENGINE_SOCK}" "$@"; }
up() { local i=0; while [ "${i}" -lt 20 ]; do ctl status >/dev/null 2>&1 && return 0; sleep 1; i=$((i+1)); done; return 1; }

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
# the filter reads the mode when it starts: a failed restart puts the previous mode back and starts the filter with it,
# so that the mode on file is always the one the filter runs (the LuCI page and a backup read it)
restart_filter() { # 1: previous content of the mode file ('' for none)
	if ${ENGINE_INIT} restart >/dev/null 2>&1 && up; then return 0; fi
	if [ -n "$1" ]; then printf '%s\n' "$1" > "${MODE_FILE}"; else rm -f "${MODE_FILE}"; fi
	if ${ENGINE_INIT} restart >/dev/null 2>&1 && up; then
		die "the filter did not come back with the new setting (see logread -e abl-engine); the previous setting is back"
	fi
	die "the filter is DOWN, also with the previous setting: DNS may not answer (see logread -e abl-engine; /etc/init.d/abl-engine restart)"
}
on() {
	local was
	case "$1" in counts|log) ;; *) die "mode must be counts or log" ;; esac
	[ -f "${CFG_DIR}/uci-servers.saved" ] || die "the DNS filter is not set up: run /etc/init.d/adblock-lean start"
	lock
	was="$(cat "${MODE_FILE}" 2>/dev/null)"
	mkdir -p "${CFG_DIR}" && echo "mode=$1" > "${MODE_FILE}" || die "can not write ${MODE_FILE}"
	restart_filter "${was}"
	say "statistics on ($1)"
}
off() {
	local was
	lock
	was="$(cat "${MODE_FILE}" 2>/dev/null)"
	rm -f "${MODE_FILE}"
	[ ! -f "${CFG_DIR}/uci-servers.saved" ] || restart_filter "${was}"
	say "statistics off"
}

case "$1" in
	status) ctl status || { echo "mode=$(mode)"; echo "loaded=0"; } ;;
	on) on "$2" ;;
	off) off ;;
	page) ctl page "$2" "$3" ${5:+"since=$5"} ${4:+"$4"} ;;
	summary) ctl summary ;;
	*) echo "usage: abl-stats.sh status | on counts|log | off | page all|blocked|allowed <n> [search] [since] | summary"; exit 1 ;;
esac
