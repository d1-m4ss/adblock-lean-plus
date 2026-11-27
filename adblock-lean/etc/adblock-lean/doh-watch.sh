#!/bin/sh
# adblock-lean-plus DoH watchdog (run by /etc/init.d/adblock-lean-doh-watch). When none of the https-dns-proxy
# proxies answers several checks in a row, dnsmasq also gets the DNS servers of the internet connection (not
# encrypted); they are removed again once the proxies answer several checks in a row.
# The servers are written to a dnsmasq servers-file and dnsmasq is told to read it again (SIGHUP): it is not
# restarted, so the blocklist stays loaded.
# Turn it off: /etc/init.d/adblock-lean-doh-watch off

DW_FILE="${DW_FILE:-/etc/adblock-lean/doh-fallback-servers}"
DW_RESOLV="${DW_RESOLV:-/tmp/resolv.conf.d/resolv.conf.auto}"
DW_INTERVAL=30 # seconds between checks
DW_FAIL_N=3    # failed checks in a row before the fallback is added
DW_OK_N=3      # good checks in a row before it is removed
DW_NAMES="openwrt.org cloudflare.com" # looked up through each proxy, one name per check in turn

dw_log() { logger -t adblock-lean-doh-watch -p "daemon.${1}" "${2}"; }

dw_ports() { uci -q show https-dns-proxy | sed -n "s/^https-dns-proxy\.[^.]*\.listen_port='\([0-9]*\)'$/\1/p"; }

# dnsmasq sections which forward to one of the proxies
dw_proxy_sections() {
	local sec s p ports
	ports="$(dw_ports)"
	for sec in $(uci -q show dhcp | sed -n 's/^dhcp\.\([^.=]*\)=dnsmasq$/\1/p')
	do
		for s in $(uci -q get "dhcp.${sec}.server")
		do
			for p in ${ports}
			do
				case "${s}" in "127.0.0.1#${p}"|"::1#${p}") echo "${sec}"; continue 3; esac
			done
		done
	done
}

# true while a dnsmasq instance relies on the proxies alone and reads the fallback file
dw_in_use() {
	local sec
	for sec in $(dw_proxy_sections)
	do
		[ "$(uci -q get "dhcp.${sec}.serversfile")" = "${DW_FILE}" ] &&
			[ "$(uci -q get "dhcp.${sec}.noresolv")" = 1 ] && return 0
	done
	return 1
}

# 1: name; true if any proxy resolves it
dw_proxies_answer() {
	local p
	for p in $(dw_ports)
	do
		nslookup -port="${p}" -timeout=3 -retry=1 "${1}" 127.0.0.1 >/dev/null 2>&1 && return 0
	done
	return 1
}

# the DNS servers of the internet connection, as servers-file lines
dw_isp_servers() {
	awk '$1 == "nameserver" && $2 !~ /^(127\.|0\.|::1$)/ { print "server=" $2 }' "${DW_RESOLV}" 2>/dev/null | sort -u
}

dw_reload() { killall -HUP dnsmasq 2>/dev/null; :; }

dw_fallback_on() {
	local new
	new="$(dw_isp_servers)"
	[ -n "${new}" ] || { [ "${dw_bad}" = "${DW_FAIL_N}" ] && dw_log warn "All DoH proxies stopped answering, and the internet connection gave no DNS server."; return 1; }
	[ "$(cat "${DW_FILE}" 2>/dev/null)" = "${new}" ] && return 0
	printf '%s\n' "${new}" > "${DW_FILE}" && dw_reload &&
		dw_log warn "All DoH proxies stopped answering: dnsmasq now also uses the DNS servers of the internet connection (not encrypted) until they answer again."
}

dw_fallback_off() {
	[ -s "${DW_FILE}" ] || return 0
	: > "${DW_FILE}" && dw_reload &&
		dw_log notice "${1:-DoH proxies answer again}: removed the connection's DNS servers added by the fallback."
}

# one check; keeps the counters dw_bad, dw_good and dw_turn
dw_check() {
	local name
	dw_in_use || { dw_fallback_off "dnsmasq no longer relies on the DoH proxies alone"; dw_bad=0 dw_good=0; return 0; }
	dw_turn=$(( (${dw_turn:-0} + 1) % 2 ))
	set -- ${DW_NAMES}
	[ "${dw_turn}" = 1 ] && name="${1}" || name="${2:-$1}"
	if dw_proxies_answer "${name}"
	then
		dw_bad=0
		[ -s "${DW_FILE}" ] || { dw_good=0; return 0; }
		dw_good=$(( ${dw_good:-0} + 1 ))
		[ "${dw_good}" -lt "${DW_OK_N}" ] || { dw_fallback_off; dw_good=0; }
	else
		dw_good=0
		dw_bad=$(( ${dw_bad:-0} + 1 ))
		# active already: follow a change of the connection's DNS servers
		[ -s "${DW_FILE}" ] && { dw_fallback_on; return 0; }
		[ "${dw_bad}" -lt "${DW_FAIL_N}" ] || dw_fallback_on
	fi
	:
}

# makes the dnsmasq instances which forward to the proxies read the fallback file
dw_setup() {
	local sec cur changed= created=
	# a missing file is not mounted into the jail of the running dnsmasq: it needs a restart
	[ -f "${DW_FILE}" ] || { : > "${DW_FILE}" && created=1; } || return 1
	for sec in $(dw_proxy_sections)
	do
		cur="$(uci -q get "dhcp.${sec}.serversfile")"
		case "${cur}" in
			"${DW_FILE}") [ -z "${created}" ] || changed=1 ;;
			'') uci set "dhcp.${sec}.serversfile=${DW_FILE}" && changed=1 ;;
			*) dw_log warn "dnsmasq '${sec}' already has a servers-file '${cur}': no DoH fallback for it." ;;
		esac
	done
	[ -n "${changed}" ] || return 0
	uci commit dhcp || return 1
	# not running yet (at boot, before it starts): it reads the setting when it starts; starting it here would be
	# before the early boot script gave it the blocklist
	! pidof dnsmasq >/dev/null || /etc/init.d/dnsmasq restart >/dev/null 2>&1
}

# removes the dnsmasq setting and the fallback file
dw_remove() {
	local sec changed=
	for sec in $(uci -q show dhcp | sed -n 's/^dhcp\.\([^.=]*\)=dnsmasq$/\1/p')
	do
		[ "$(uci -q get "dhcp.${sec}.serversfile")" = "${DW_FILE}" ] || continue
		uci delete "dhcp.${sec}.serversfile" && changed=1
	done
	[ -z "${changed}" ] || { uci commit dhcp && /etc/init.d/dnsmasq restart >/dev/null 2>&1; }
	rm -f "${DW_FILE}"
}

dw_main() {
	dw_bad=0 dw_good=0 dw_turn=0
	while :
	do
		# wait first: at boot the proxies are not up yet
		sleep "${DW_INTERVAL}" &
		wait ${!}
		dw_check
	done
}

# run when executed, only define the functions when sourced
case "${0##*/}" in doh-watch.sh) dw_main ;; esac
