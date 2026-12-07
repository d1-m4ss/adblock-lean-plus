#!/bin/sh
# Tests the two guards against a dead upstream DNS (a firmware upgrade that dropped https-dns-proxy):
#  - the early boot script removes the servers of a missing https-dns-proxy from dnsmasq (on a uci copy);
#  - test_doms_unanswered tells "the blockset blocks its test domains" (NXDOMAIN) from "no answer".
# Runs on OpenWrt (a router or the rootfs container), works only in its own temporary directory.
# usage: sh tests/test-dns-fallback.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

B="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T}"' EXIT

luci_skip_dialogs=1 MSGS_DEST=/dev/null
export luci_skip_dialogs MSGS_DEST
. "${B}/adblock-lean" || exit 1
ABL_CFG_DIR="${T}/cfg" ABL_RUN_DIR="${T}/run" ABL_TMP_DIR="${T}/tmp" ABL_CURR_LOG_FILE="${T}/log"
ABL_EARLY_SERVICE_PATH="${T}/early" AWK_CMD=awk SED_CMD=sed
for f in abl-lib.sh abl-process.sh abl-manage.sh
do
	. "${B}/usr/lib/adblock-lean/${f}" || exit 1
done
mkdir -p "${ABL_CFG_DIR}" "${T}/bin" "${T}/uci" || exit 1
LOG_CMD=true SED_CMD=sed

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"
}

### early boot script

ln() { :; } # no link in /etc/rc.d
mk_early_boot_script || { echo "FAIL mk_early_boot_script"; exit 1; }
unset -f ln
UCI_BIN="$(command -v uci)" || { echo "FAIL no uci"; exit 1; }

printf '#!/bin/sh\nexec %s -c %s -t %s "$@"\n' "${UCI_BIN}" "${T}/uci" "${T}/uci-save" > "${T}/bin/uci"
printf '#!/bin/sh\nshift 4; echo "$*" >> %s\n' "${T}/logger.out" > "${T}/bin/logger"
chmod +x "${T}/bin/uci" "${T}/bin/logger"

DOH_CFG="config https-dns-proxy
	option listen_port '5053'
config https-dns-proxy
	option listen_port '5054'
config https-dns-proxy
	option listen_port '5055'"

# 1: dhcp config 2: https-dns-proxy config (none if empty) 3: init script present (1/0)
# 4: the installer's marker present (default 1)
# sets got: the servers and noresolv of every dnsmasq section, logged: logger lines
early() {
	rm -rf "${T}/uci" "${T}/uci-save" "${T}/logger.out"; mkdir -p "${T}/uci" "${T}/uci-save" # globs are off (set -f)
	printf '%s\n' "${1}" > "${T}/uci/dhcp"
	[ -n "${2}" ] && printf '%s\n' "${2}" > "${T}/uci/https-dns-proxy"
	: > "${T}/doh-init"; chmod -x "${T}/doh-init"
	[ "${3}" = 1 ] && chmod +x "${T}/doh-init"
	rm -f "${ABL_CFG_DIR}/doh-added-by-installer"
	[ "${4:-1}" = 1 ] && : > "${ABL_CFG_DIR}/doh-added-by-installer"
	(
		PATH="${T}/bin:${PATH}" DOH_INIT="${T}/doh-init"
		. "${ABL_EARLY_SERVICE_PATH}"
		boot
	)
	got="$("${T}/bin/uci" -q show dhcp | sed -n -E "s/^dhcp\.([^.]*)\.(server|noresolv)=/\1 \2=/p" | tr '\n' ' ' | sed 's/ $//')"
	logged=0; [ -s "${T}/logger.out" ] && logged="$(grep -c 'https-dns-proxy is not installed' "${T}/logger.out")"
}

DHCP_DOH="config dnsmasq 'main'
	list server '/pool.ntp.org/1.1.1.1'
	list server '127.0.0.1#5053'
	list server '127.0.0.1#5054'
	list server '127.0.0.1#5055'
	option noresolv '1'"

early "${DHCP_DOH}" "${DOH_CFG}" 0
check "proxies gone: their servers and noresolv removed, NTP exception kept" "${got} ${logged}" \
	"main server='/pool.ntp.org/1.1.1.1' 1"

early "${DHCP_DOH}
	list server '8.8.8.8'" "${DOH_CFG}" 0
check "proxies gone, a plain server left: noresolv kept" "${got} ${logged}" \
	"main server='/pool.ntp.org/1.1.1.1' '8.8.8.8' main noresolv='1' 1"

early "${DHCP_DOH}" "${DOH_CFG}" 1
check "proxies installed: nothing changed" "${got} ${logged}" \
	"main server='/pool.ntp.org/1.1.1.1' '127.0.0.1#5053' '127.0.0.1#5054' '127.0.0.1#5055' main noresolv='1' 0"

early "${DHCP_DOH}" "" 0
check "no https-dns-proxy config: nothing changed" "${got} ${logged}" \
	"main server='/pool.ntp.org/1.1.1.1' '127.0.0.1#5053' '127.0.0.1#5054' '127.0.0.1#5055' main noresolv='1' 0"

early "config dnsmasq 'main'
	list server '127.0.0.1#5353'
	option noresolv '1'" "${DOH_CFG}" 0
check "another local server (not a proxy port): nothing changed" "${got} ${logged}" \
	"main server='127.0.0.1#5353' main noresolv='1' 0"

early "${DHCP_DOH}
config dnsmasq 'second'
	list server '127.0.0.1#5054'
	option noresolv '1'" "${DOH_CFG}" 0
check "two instances: both fall back" "${got} ${logged}" \
	"main server='/pool.ntp.org/1.1.1.1' 2"

early "config dnsmasq 'main'
	list server '::1#5053'
	option noresolv '1'" "${DOH_CFG}" 0
check "IPv6 loopback form '::1#port' is removed too" "[${got}] ${logged}" "[] 1"

early "${DHCP_DOH}" "${DOH_CFG}" 0 0
check "DoH not set up by the installer (own resolver on such a port?): nothing changed" "${got} ${logged}" \
	"main server='/pool.ntp.org/1.1.1.1' '127.0.0.1#5053' '127.0.0.1#5054' '127.0.0.1#5055' main noresolv='1' 0"

early "${DHCP_DOH}
	list server '/#/9.9.9.9'" "${DOH_CFG}" 0
check "a catch-all '/#/' server counts as plain: noresolv kept" "${got} ${logged}" \
	"main server='/pool.ntp.org/1.1.1.1' '/#/9.9.9.9' main noresolv='1' 1"

### test_doms_unanswered: nslookup answers as seen from dnsmasq 2.93 with BusyBox nslookup

# answers ${ANSWER_<domain with _ for .>}: nx (blocked), to (no upstream answer), ok (resolved);
# the test domain embedded in the blockset: ${OWN} (default ok; 'to' when dnsmasq itself does not answer)
fake_nslookup() {
	local dom a
	eval "dom=\${$(( $# - 1 ))}"
	case "${dom}" in
		*-"${ABL_TEST_DOM_BASE}") a="${OWN:-ok}" ;;
		*) eval "a=\${ANSWER_$(printf %s "${dom}" | tr . _)}"
	esac
	echo "${@}" >> "${T}/nslookup.args"
	case "${a}" in
		nx) printf 'Server:\t\t127.0.0.1\n\n** server can%st find %s: NXDOMAIN\n' "'" "${dom}"; return 1 ;;
		to) printf ';; connection timed out; no servers could be reached\n'; return 1 ;;
		ok) printf 'Name:\t%s\nAddress: 192.0.2.1\n' "${dom}" ;;
	esac
}
NSLOOKUP_CMD=fake_nslookup SET_IDS=01

# 1: answers for google.com microsoft.com 2: instances 3: nameservers of instance 'i1'
# sets rv, args: those of the first lookup of a test domain
unanswered() {
	ANSWER_google_com="${1%% *}" ANSWER_microsoft_com="${1##* }"
	NS__i1="${3}"
	rm -f "${T}/nslookup.args"
	set_params 01 "dmsq_instances=${2}"
	test_doms_unanswered 01 "google.com microsoft.com"
	rv=${?}
	args="$(grep -v -e "-${ABL_TEST_DOM_BASE} " "${T}/nslookup.args" 2>/dev/null | head -n1)"
}

unanswered "to to" i1 "127.0.0.1#5353 ::1#5353"
check "no answer at all: upstream down" "${rv} ${args}" "0 -port=5353 -timeout=2 -retry=1 google.com 127.0.0.1"
OWN=to # (an assignment before a function call stays set in ash)
unanswered "to to" i1 "127.0.0.1"
check "dnsmasq itself does not answer: not judged as upstream down" "${rv}" "1"
OWN=ok
unanswered "to nx" i1 "127.0.0.1"
check "one test domain blocked: the blockset" "${rv}" "1"
unanswered "nx to" i1 ""
check "first test domain blocked, default nameserver" "${rv} ${args}" "1 -port=53 -timeout=2 -retry=1 google.com 127.0.0.1"
unanswered "ok to" i1 "127.0.0.1"
check "resolves now: not blocked" "${rv}" "0"
unanswered "to to" "" "127.0.0.1"
check "no dnsmasq instance: not judged" "${rv}" "1"

### keep_if_upstream_down, and its call after the test domain lookups in try_install_blocksets

SET_IDS="01 02"
set_params 01 dmsq_instances=i1
set_params 02 dmsq_instances=i1
NS__i1=127.0.0.1
RECS="01=google.com microsoft.com
02=google.com"
passed=02
ANSWER_google_com=to ANSWER_microsoft_com=to
keep_if_upstream_down passed "${RECS}"
check "upstream down: the failed blockset is added to the passed ones" "${passed}" "02 01"
passed=02
ANSWER_microsoft_com=nx
keep_if_upstream_down passed "${RECS}"
check "blocks a test domain: not added" "${passed}" "02"
passed="01 02"
rm -f "${T}/nslookup.args"
keep_if_upstream_down passed "${RECS}"
check "already passed blocksets are not looked up again" "${passed} $(cat "${T}/nslookup.args" 2>/dev/null | wc -l)" "01 02 0"
calls="$(awk '/^try_install_blocksets\(\)/ { on = 1 } on && /lookup_test_doms td_passed_ids/ { l = NR }
	on && l && NR == l + 2 { print; exit }' "${B}/usr/lib/adblock-lean/abl-manage.sh")"
check "try_install_blocksets calls it after the lookups" "${calls}" '		keep_if_upstream_down checked_ok_ids "${td_recs}"'

### native engine: no binary, no filter -> the saved upstreams go back before dnsmasq starts

# 1: binary present (1/0) 2: saved list present (1/0); sets got: the servers of the dnsmasq section
early_native() {
	rm -rf "${T}/uci" "${T}/uci-save" "${T}/logger.out" "${T}/priv"; mkdir -p "${T}/uci" "${T}/uci-save"
	printf "config dnsmasq 'main'\n\tlist server '/lan.example/10.0.0.1'\n\tlist server '127.0.0.1#5359'\n\toption noresolv '1'\n" > "${T}/uci/dhcp"
	rm -f "${ABL_CFG_DIR}/doh-added-by-installer" "${ABL_CFG_DIR}/uci-servers.saved"
	[ "${2}" = 1 ] && printf '127.0.0.1#5053\n127.0.0.1#5054\n' > "${ABL_CFG_DIR}/uci-servers.saved"
	[ "${MARK_DOH:-0}" = 1 ] && : > "${ABL_CFG_DIR}/doh-added-by-installer"
	printf '#!/bin/sh\n[ "$1" = --version ] && echo ok\n' > "${T}/engine"; chmod +x "${T}/engine"
	[ "${1}" = 1 ] || rm -f "${T}/engine"
	(
		PATH="${T}/bin:${PATH}" DOH_INIT="${T}/doh-init" ABL_ENGINE_BIN="${T}/engine" ABL_LIB_DIR="${B}/usr/lib/adblock-lean" \
		ABL_UCI_CONFDIR="${T}/uci" ABL_UCI_PRIV="${T}/priv" ABL_ENGINE_UPSTREAMS="${T}/ups" ABL_ENGINE_UCI_SAVED="${ABL_CFG_DIR}/uci-servers.saved"
		export ABL_ENGINE_BIN ABL_UCI_CONFDIR ABL_UCI_PRIV ABL_ENGINE_UPSTREAMS ABL_ENGINE_UCI_SAVED
		. "${ABL_EARLY_SERVICE_PATH}"
		boot
	)
	got="$("${T}/bin/uci" -q show dhcp | sed -n -E "s/^dhcp\.([^.]*)\.server=/\1 server=/p")"
}
early_native 0 1
check "native: binary gone, upstreams restored" "${got}" "main server='/lan.example/10.0.0.1' '127.0.0.1#5053' '127.0.0.1#5054'"
early_native 1 1
check "native: binary present, nothing changed" "${got}" "main server='/lan.example/10.0.0.1' '127.0.0.1#5359'"
early_native 0 0
check "native: not applied (no saved list), nothing changed" "${got}" "main server='/lan.example/10.0.0.1' '127.0.0.1#5359'"
# the proxies the installer added are gone: out of the path only while the filter uses them, not with the forwarder
rm -f "${T}/doh-init" "${ABL_CFG_DIR}/forwarder.conf"
MARK_DOH=1; early_native 1 1
check "native: proxies gone, upstreams restored" "${got}" "main server='/lan.example/10.0.0.1' '127.0.0.1#5053' '127.0.0.1#5054'"
: > "${ABL_CFG_DIR}/forwarder.conf"; early_native 1 1
check "native: proxies gone but the forwarder in use, nothing changed" "${got}" "main server='/lan.example/10.0.0.1' '127.0.0.1#5359'"
rm -f "${ABL_CFG_DIR}/forwarder.conf"; MARK_DOH=0

if [ "${fails}" = 0 ]
then echo "PASS ${n}/${n}"
else echo "FAIL ${fails}/${n}"; exit 1
fi
