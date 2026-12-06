#!/bin/sh
# adblock-lean-plus: moves the dnsmasq upstreams between the DoH proxies and the native filter.
#   apply   dnsmasq 'server' list := the domain-specific servers it already has + 127.0.0.1#5359 (the filter);
#           the general servers (the DoH proxies) are saved and become the filter's upstreams (upstreams.conf)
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
	[ "$(P -q get abldhcp.@dnsmasq[0].noresolv)" = 1 ] || die "noresolv is not 1: resolvers of the ISP would bypass the filter"
	case "$(R -q get https-dns-proxy.config.dnsmasq_config_update)" in ''|-) ;; *) die "https-dns-proxy.config.dnsmasq_config_update is not '-': it would rewrite the server list" ;; esac
	gen="$(general)"
	[ -n "${gen}" ] || die "dnsmasq has no general upstream servers to hand over to the filter"
	for s in ${gen}; do
		case "${s}" in 127.*"#"[0-9]*) ;; *) die "general server '${s}' is not a loopback proxy (127.x.x.x#port): the filter takes loopback upstreams only" ;; esac
		case "${s}" in "${FILTER}") die "the filter is already one of several general servers: fix the list by hand" ;; esac
	done
	# the list as it was, for revert and the ... filter's upstreams
	printf '%s\n' ${gen} > "${SAVED}.tmp" && mv -f "${SAVED}.tmp" "${SAVED}" || die "can not write ${SAVED}"
	for s in ${gen}; do printf '%s\n' "${s}" | sed 's/#/:/'; done > "${UPS}.tmp" && mv -f "${UPS}.tmp" "${UPS}" || die "can not write ${UPS}"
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
			rm -f "${SAVED}" "${CSAVED}"
			echo "reverted (cachesize only)"; exit 0
		fi
		rm -f "${SAVED}"
		echo "not applied"; exit 0
	fi
	[ -s "${SAVED}" ] || die "no saved server list (${SAVED}): can not revert"
	if [ -s "${CSAVED}" ]; then
		cs="$(cat "${CSAVED}")"
		if [ "${cs}" = - ]; then P -q delete abldhcp.@dnsmasq[0].cachesize; else P set "abldhcp.@dnsmasq[0].cachesize=${cs}"; fi
	fi
	# shellcheck disable=SC2046
	set_list $(domain_specific) $(cat "${SAVED}")
	rm -f "${SAVED}" "${CSAVED}"
	echo reverted
	;;
*) die "usage: $0 apply|revert|status" ;;
esac
