#!/bin/sh
# adblock-lean-plus: moves the dnsmasq upstreams between the DoH proxies and the native filter.
#   apply   dnsmasq 'server' list := the domain-specific servers it already has + 127.0.0.1#5359 (the filter);
#           the general servers (the DoH proxies) are saved and become the filter's upstreams (upstreams.conf)
#           Without loopback proxies (the internet connection's DNS, or plain servers) the filter forwards to a small
#           forwarder on 127.0.0.1:5300 (forwarder.conf, run by /etc/init.d/abl-engine), which asks those.
#   revert  the saved general servers go back (the filter entry is removed); safe to run any time, also without a binary
#   status  prints 'applied' or 'not applied'
# The change is made on a private copy of /etc/config/dhcp (package name 'abldhcp': uci keeps pending changes per package
# name, so other pending LuCI changes are neither read nor committed) and the file is then replaced atomically with its
# owner and mode kept. Restarting dnsmasq is the caller's job. Router changes: only inside a guarded window.
# env (tests): ABL_UCI_CONFDIR, ABL_UCI_PRIV, ABL_ENGINE_UPSTREAMS, ABL_ENGINE_UCI_SAVED
FILTER='127.0.0.1#5359'
CONFDIR="${ABL_UCI_CONFDIR:-/etc/config}"
PRIV="${ABL_UCI_PRIV:-/tmp/.abl-uci-conf}"
UPS="${ABL_ENGINE_UPSTREAMS:-/etc/adblock-lean/upstreams.conf}"
SAVED="${ABL_ENGINE_UCI_SAVED:-/etc/adblock-lean/uci-servers.saved}"
CSAVED="${ABL_ENGINE_CS_SAVED:-${SAVED%/*}/cachesize.saved}" # dnsmasq cachesize as it was ("-": not set); the filter has the cache
BIN="${ABL_ENGINE_BIN:-/usr/libexec/adblock-lean/abl-engine}"
FWD="${ABL_ENGINE_FWD:-${SAVED%/*}/forwarder.conf}"   # the forwarder's dnsmasq config (only without loopback proxies)
NRSAVED="${SAVED%/*}/noresolv.saved"                  # dnsmasq noresolv as it was ("-": not set)
FWD_PORT=5300
R() { uci -c "${CONFDIR}" "$@"; }   # reads of the live configuration
P() { uci -c "${PRIV}" "$@"; }      # the private copy
die() { echo "abl-native-uci: $*" >&2; exit 1; }
rm -rf "${PRIV}"; set -f
mkdir -p "${PRIV}" || die "can not create ${PRIV}"
[ -f "${CONFDIR}/dhcp" ] || die "${CONFDIR}/dhcp not found"
cp "${CONFDIR}/dhcp" "${PRIV}/abldhcp" || die "can not copy dhcp"
trap 'rm -rf "${PRIV}" /tmp/.uci/abldhcp' EXIT

sect="$(P -q show abldhcp | grep -c '=dnsmasq$')"
[ "${sect}" = 1 ] || die "exactly one dnsmasq section is needed in dhcp (found ${sect})"
cur="$(P -q get abldhcp.@dnsmasq[0].server)"

set_list() { # 1..: the new list
	P -q delete abldhcp.@dnsmasq[0].server
	for s in "$@"; do P add_list "abldhcp.@dnsmasq[0].server=${s}" || die "add_list failed"; done
	P commit abldhcp || die "commit failed"
	cp -p "${CONFDIR}/dhcp" "${CONFDIR}/dhcp.abl-tmp" && cat "${PRIV}/abldhcp" > "${CONFDIR}/dhcp.abl-tmp" &&
		mv -f "${CONFDIR}/dhcp.abl-tmp" "${CONFDIR}/dhcp" || die "can not replace ${CONFDIR}/dhcp"
}
domain_specific() { for s in ${cur}; do case "${s}" in /*) printf '%s\n' "${s}" ;; esac; done; }
general() { for s in ${cur}; do case "${s}" in /*) ;; *) printf '%s\n' "${s}" ;; esac; done; }

case "${1}" in
status)
	[ "$(general)" = "${FILTER}" ] && echo applied || echo "not applied"
	;;
apply)
	[ "$(P -q get abldhcp.@dnsmasq[0].dnssec)" = 1 ] && die "dnssec is on: dnsmasq needs its cache then"
	if [ "$(general)" = "${FILTER}" ]; then
		# applied by an earlier version: only dnsmasq's own cache is still to be given up
		[ -s "${CSAVED}" ] && { echo "already applied"; exit 0; }
		cs="$(P -q get abldhcp.@dnsmasq[0].cachesize)"
		[ "${cs}" = 0 ] && { echo "already applied"; exit 0; }
		printf '%s\n' "${cs:--}" > "${CSAVED}.tmp" && mv -f "${CSAVED}.tmp" "${CSAVED}" || die "can not write ${CSAVED}"
		P set abldhcp.@dnsmasq[0].cachesize=0 || die "can not set cachesize"
		# shellcheck disable=SC2046
		set_list $(domain_specific) $(general)
		echo "applied (cachesize moved)"; exit 0
	fi
	[ -x "${BIN}" ] && "${BIN}" --version >/dev/null 2>&1 || die "binary ${BIN} is missing or does not run: refusing to point dnsmasq at the filter"
	case "$(R -q get https-dns-proxy.config.dnsmasq_config_update)" in ''|-) ;; *) die "https-dns-proxy.config.dnsmasq_config_update is not '-': it would rewrite the server list" ;; esac
	gen="$(general)"
	nr="$(P -q get abldhcp.@dnsmasq[0].noresolv)"
	# the filter's entry removed by hand and nothing put instead: what was there before it
	[ "${nr}" != 1 ] || [ -n "${gen}" ] || [ ! -s "${SAVED}" ] || gen="$(cat "${SAVED}")"
	local_proxies=1
	[ "${nr}" = 1 ] && [ -n "${gen}" ] || local_proxies=0
	for s in ${gen}; do
		case "${s}" in "${FILTER}") die "the filter is already one of several general servers: fix the list by hand" ;; esac
		case "${s}" in 127.*"#"[0-9]*) ;; *) local_proxies=0 ;; esac
	done
	[ "${nr}" != 1 ] || [ -n "${gen}" ] || die "dnsmasq has no upstream servers (noresolv is 1 and no general server)"
	# the list as it was, for revert
	: > "${SAVED}.tmp" && { [ -z "${gen}" ] || printf '%s\n' ${gen} > "${SAVED}.tmp"; } && mv -f "${SAVED}.tmp" "${SAVED}" || die "can not write ${SAVED}"
	# a value saved earlier is the original one (a second apply would find our 1)
	[ -s "${NRSAVED}" ] || printf '%s\n' "${nr:--}" > "${NRSAVED}" || die "can not write ${NRSAVED}"
	if [ "${local_proxies}" = 0 ] && netstat -lnu 2>/dev/null | grep -qE "(127\.0\.0\.1|0\.0\.0\.0|::):${FWD_PORT} " && ! pgrep -f "${FWD}" >/dev/null 2>&1; then
		rm -f "${SAVED}" "${NRSAVED}"
		die "port ${FWD_PORT} is taken by another program: the forwarder needs it"
	fi
	if [ "${local_proxies}" = 1 ]; then
		rm -f "${FWD}"
		for s in ${gen}; do printf '%s\n' "${s}" | sed 's/#/:/'; done > "${UPS}.tmp"
	else
		{
			printf 'port=%s\nlisten-address=127.0.0.1\nbind-interfaces\nno-hosts\ncache-size=0\npid-file=\n' "${FWD_PORT}"
			for s in ${gen}; do printf 'server=%s\n' "${s}"; done
			if [ "${nr}" = 1 ]; then echo no-resolv
			else rf="$(P -q get abldhcp.@dnsmasq[0].resolvfile)"; printf 'resolv-file=%s\n' "${rf:-/tmp/resolv.conf.d/resolv.conf.auto}"; fi
		} > "${FWD}.tmp" && mv -f "${FWD}.tmp" "${FWD}" || die "can not write ${FWD}"
		printf '127.0.0.1:%s\n' "${FWD_PORT}" > "${UPS}.tmp"
		P set abldhcp.@dnsmasq[0].noresolv=1 || die "can not set noresolv"
	fi
	chmod 644 "${UPS}.tmp"	# read by the filter, which is not root (the web page has umask 077)
	mv -f "${UPS}.tmp" "${UPS}" || die "can not write ${UPS}"
	# dnsmasq keeps no cache of its own: the filter has one, and an answer cached before a list update must not outlive it
	cs="$(P -q get abldhcp.@dnsmasq[0].cachesize)"
	# a value saved earlier is the original one (a second apply would find our 0)
	[ -s "${CSAVED}" ] || { printf '%s\n' "${cs:--}" > "${CSAVED}.tmp" && mv -f "${CSAVED}.tmp" "${CSAVED}" || die "can not write ${CSAVED}"; }
	P set abldhcp.@dnsmasq[0].cachesize=0 || die "can not set cachesize"
	# shellcheck disable=SC2046
	set_list $(domain_specific) "${FILTER}"
	# the filter starts at boot, before dnsmasq
	[ -x /etc/init.d/abl-engine ] && /etc/init.d/abl-engine enable >/dev/null 2>&1
	echo applied
	;;
revert)
	# not applied any more only when general servers exist and the filter is not among them (put back by hand); an empty
	# list or the filter next to other servers goes the full way below: the saved list must not be lost
	if [ -n "$(general)" ] && ! general | grep -qx "${FILTER}"; then
		# the servers were put back by hand: what is left of the change is dnsmasq's cachesize (and the saved files)
		if [ -s "${CSAVED}" ]; then
			cs="$(cat "${CSAVED}")"
			if [ "${cs}" = - ]; then P -q delete abldhcp.@dnsmasq[0].cachesize; else P set "abldhcp.@dnsmasq[0].cachesize=${cs}"; fi
			# shellcheck disable=SC2046
			set_list $(domain_specific) $(general)
			rm -f "${SAVED}" "${CSAVED}" "${NRSAVED}" "${FWD}"
			echo "reverted (cachesize only)"; exit 0
		fi
		rm -f "${SAVED}" "${NRSAVED}" "${FWD}"
		echo "not applied"; exit 0
	fi
	[ -f "${SAVED}" ] || die "no saved server list (${SAVED}): can not revert"
	if [ -s "${CSAVED}" ]; then
		cs="$(cat "${CSAVED}")"
		if [ "${cs}" = - ]; then P -q delete abldhcp.@dnsmasq[0].cachesize; else P set "abldhcp.@dnsmasq[0].cachesize=${cs}"; fi
	fi
	if [ -s "${NRSAVED}" ]; then
		nr="$(cat "${NRSAVED}")"
		if [ "${nr}" = - ]; then P -q delete abldhcp.@dnsmasq[0].noresolv; else P set "abldhcp.@dnsmasq[0].noresolv=${nr}"; fi
	fi
	# shellcheck disable=SC2046
	set_list $(domain_specific) $(cat "${SAVED}")
	rm -f "${SAVED}" "${CSAVED}" "${NRSAVED}" "${FWD}"
	echo reverted
	;;
*) die "usage: $0 apply|revert|status" ;;
esac
