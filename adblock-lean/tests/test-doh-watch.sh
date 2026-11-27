#!/bin/sh
# Tests the DoH watchdog (etc/adblock-lean/doh-watch.sh): hysteresis, when it acts, and its dnsmasq setting.
# Runs on OpenWrt (a router or the rootfs container), on a copy of the uci config in its own temporary directory.
# usage: sh tests/test-doh-watch.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

B="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T}"' EXIT

UCI_BIN="$(command -v uci)" || { echo "FAIL no uci"; exit 1; }
uci() { "${UCI_BIN}" -c "${T}/uci" -t "${T}/uci-save" "$@"; }
logger() { shift 4; echo "$*" >> "${T}/log"; }
killall() { echo "killall $*" >> "${T}/hup"; }
nslookup() { echo "$*" >> "${T}/queries"; [ "${ANSWER}" = 1 ]; }
DW_FILE="${T}/fallback" DW_RESOLV="${T}/resolv"
. "${B}/etc/adblock-lean/doh-watch.sh" || exit 1

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"
}

# 1: dhcp config
setup_uci() {
	rm -rf "${T}/uci" "${T}/uci-save" "${T}/log" "${T}/hup" "${T}/queries" "${DW_FILE}"
	mkdir -p "${T}/uci" "${T}/uci-save"
	printf '%s\n' "${1}" > "${T}/uci/dhcp"
	printf 'config https-dns-proxy\n\toption listen_port %s\n' "'5053'" "'5054'" > "${T}/uci/https-dns-proxy"
	printf 'search lan\nnameserver 127.0.0.1\nnameserver 192.0.2.53\nnameserver ::1\nnameserver 2001:db8::53\n' > "${DW_RESOLV}"
	: > "${DW_FILE}"
	dw_bad=0 dw_good=0 dw_turn=0
}

DHCP="config dnsmasq 'main'
	list server '/pool.ntp.org/1.1.1.1'
	list server '127.0.0.1#5053'
	list server '127.0.0.1#5054'
	option noresolv '1'
	option serversfile '${DW_FILE}'"

lines() { [ -f "${1}" ] && wc -l < "${1}" | tr -d ' ' || echo 0; }
servers() { tr '\n' ' ' < "${DW_FILE}" | sed 's/ $//'; }
state() { echo "[$(servers)] hup=$(lines "${T}/hup")"; }

setup_uci "${DHCP}"
ANSWER=0
dw_check; dw_check
check "two failed checks: nothing yet" "$(state)" "[] hup=0"
dw_check
check "third failed check in a row: the connection's DNS servers are added, dnsmasq rereads" "$(state)" \
	"[server=192.0.2.53 server=2001:db8::53] hup=1"
dw_check; dw_check
check "still failing: not written again" "$(state)" "[server=192.0.2.53 server=2001:db8::53] hup=1"
printf 'nameserver 198.51.100.9\n' > "${DW_RESOLV}"
dw_check
check "the connection's DNS servers changed meanwhile: followed" "$(state)" "[server=198.51.100.9] hup=2"
ANSWER=1
dw_check; dw_check
check "two good checks: fallback still on" "$(state)" "[server=198.51.100.9] hup=2"
ANSWER=0; dw_check; ANSWER=1; dw_check; dw_check
check "a failure in between restarts the count" "$(state)" "[server=198.51.100.9] hup=2"
dw_check
check "third good check in a row: DoH only again" "$(state)" "[] hup=3"

setup_uci "${DHCP}"
ANSWER=0; dw_check; dw_check; ANSWER=1; dw_check; ANSWER=0; dw_check; dw_check
check "failures not in a row do not add the fallback" "$(state)" "[] hup=0"

setup_uci "${DHCP}"
: > "${DW_RESOLV}"
ANSWER=0; dw_check; dw_check; dw_check; dw_check
check "no DNS server from the connection: nothing written, said once" "$(state) $(grep -c 'no DNS server' "${T}/log")" "[] hup=0 1"

setup_uci "${DHCP}"
rm -f "${T}/queries"
ANSWER=0; dw_check; dw_check
check "queries go through each proxy, the name alternating" "$(awk '{ print $1, $4 }' "${T}/queries" | tr '\n' ' ' | sed 's/ $//')" \
	"-port=5053 openwrt.org -port=5054 openwrt.org -port=5053 cloudflare.com -port=5054 cloudflare.com"

setup_uci "$(printf '%s\n' "${DHCP}" | grep -v noresolv)"
ANSWER=0; dw_check; dw_check; dw_check
check "dnsmasq also uses other servers (no noresolv): idle, nothing looked up" "$(state) $(lines "${T}/queries")" "[] hup=0 0"

setup_uci "$(printf '%s\n' "${DHCP}" | grep -v 127.0.0.1)"
echo "server=192.0.2.53" > "${DW_FILE}"
ANSWER=0; dw_check
check "dnsmasq no longer forwards to the proxies: an active fallback is removed" "$(state)" "[] hup=1"

### the dnsmasq setting

restarts() { lines "${T}/restart"; }
mkdir -p "${T}/init.d"
setup_uci "$(printf '%s\n' "${DHCP}" | grep -v serversfile)
config dnsmasq 'other'
	list server '8.8.8.8'"
rm -f "${T}/restart"
pidof() { [ -z "${DNSMASQ_DOWN}" ]; }
# the dnsmasq init script is called by path
sed "s|/etc/init.d/dnsmasq restart >/dev/null 2>&1|echo restart >> ${T}/restart|g" "${B}/etc/adblock-lean/doh-watch.sh" > "${T}/doh-watch-test.sh"
. "${T}/doh-watch-test.sh"
rm -f "${DW_FILE}"
dw_setup
check "setup: file created, servers-file set only for the instance using the proxies, one restart" \
	"$([ -f "${DW_FILE}" ] && echo file) $(uci -q get dhcp.main.serversfile) [$(uci -q get dhcp.other.serversfile)] $(restarts)" \
	"file ${DW_FILE} [] 1"
dw_setup
check "setup again: nothing to change" "$(restarts)" "1"
uci set dhcp.main.serversfile=/etc/other; uci commit dhcp
dw_setup
check "a servers-file of someone else is kept" "$(uci -q get dhcp.main.serversfile) $(restarts) $(grep -c 'already has a servers-file' "${T}/log")" "/etc/other 1 1"
uci set dhcp.main.serversfile="${DW_FILE}"; uci commit dhcp
dw_remove
check "remove: setting and file gone, one restart" \
	"[$(uci -q get dhcp.main.serversfile)] $([ -f "${DW_FILE}" ] && echo file) $(restarts)" "[]  2"

### the init script: no fallback is left over at start or after stop

. "${B}/etc/adblock-lean/doh-watch.init" || exit 1
DW_SCRIPT="${T}/doh-watch-test.sh"
procd_open_instance() { :; }; procd_set_param() { :; }; procd_close_instance() { :; }
stop() { echo stop >> "${T}/rc"; service_stopped; }
setup_uci "${DHCP}"
echo "server=192.0.2.53" > "${DW_FILE}"
start_service
check "start: a leftover fallback is removed first" "$(state)" "[] hup=1"
echo "server=192.0.2.53" > "${DW_FILE}"
service_stopped
check "after stop: removed" "$(state)" "[] hup=2"
rm -f "${DW_FILE}" "${T}/restart"
dw_setup
check "setup with the option set but the file missing: created, dnsmasq restarted" \
	"$([ -f "${DW_FILE}" ] && echo file) $(restarts)" "file 1"
DW_RCD="${T}/rc.d"
links() { mkdir -p "${DW_RCD}"; : > "${DW_RCD}/S18adblock-lean-doh-watch"; : > "${DW_RCD}/K05adblock-lean-doh-watch"; : > "${DW_RCD}/S19dnsmasq"; }
rcd() { (set +f; cd "${DW_RCD}" && ls | tr '\n' ' '); }
links; rm -f "${T}/rc"
echo "server=192.0.2.53" > "${DW_FILE}"
disable
check "disable: stopped, fallback removed, only its own boot links removed" \
	"$(cat "${T}/rc") [$(servers)] $(rcd)" "stop [] S19dnsmasq "
links; rm -f "${T}/rc"
off
check "off: disabled, setting removed" "$(cat "${T}/rc") [$(uci -q get dhcp.main.serversfile)] $(rcd)" "stop [] S19dnsmasq "
setup_uci "${DHCP}"; links; rm -f "${T}/rc"
DW_SCRIPT="${T}/missing.sh"
# the dnsmasq init script is called by path here too
uci set dhcp.main.serversfile="${DW_FILE}"; uci commit dhcp
remove_setting_saved="$(type remove_setting >/dev/null 2>&1 && echo defined)"
sed "s|/etc/init.d/dnsmasq restart >/dev/null 2>&1|echo restart >> ${T}/restart|g" "${B}/etc/adblock-lean/doh-watch.init" > "${T}/init-test"
. "${T}/init-test"; DW_SCRIPT="${T}/missing.sh"
stop() { echo stop >> "${T}/rc"; }
rm -f "${T}/restart"
off
check "off without the watchdog's script: setting and file removed" \
	"${remove_setting_saved} [$(uci -q get dhcp.main.serversfile)] $([ -f "${DW_FILE}" ] && echo file) $(restarts)" "defined []  1"
DW_SCRIPT="${T}/doh-watch-test.sh"
start_service_rv() { DW_SCRIPT="${T}/missing.sh"; start_service; echo "${?}"; }
check "start without the script fails, the shell goes on" "$(start_service_rv)" "1"
DW_SCRIPT="${T}/doh-watch-test.sh"
setup_uci "$(printf '%s\n' "${DHCP}" | grep -v serversfile)"
rm -f "${T}/restart" "${DW_FILE}"
DNSMASQ_DOWN=1
dw_setup
check "dnsmasq not running (boot): the setting is made, nothing started" "$(uci -q get dhcp.main.serversfile) $(restarts)" "${DW_FILE} 0"
DNSMASQ_DOWN=
check "starts before dnsmasq" "${START}" "18"

if [ "${fails}" = 0 ]
then echo "PASS ${n}/${n}"
else echo "FAIL ${fails}/${n}"; exit 1
fi
