#!/bin/sh
# Tests that the installer (tools/remote-install.sh) does not recommend the DoH proxies on a router with 128 MB of RAM.
# Needs only sh and awk. usage: sh tests/test-doh-low-ram.sh [path/to/remote-install.sh]
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

D="$(dirname "$0")"
R="${1:-${D}/../../tools/remote-install.sh}"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T}"' EXIT

awk '/^doh_default\(\) \{$/ { on = 1 } on { print } on && /^}$/ { exit }' "${R}" > "${T}/f.sh"
[ -s "${T}/f.sh" ] || { echo "can not extract doh_default from ${R}"; exit 1; }
. "${T}/f.sh"
say() { echo "$*" >> "${T}/out"; }

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"
}
# 1: other resolvers 2: MemTotal KB; prints rec and the number of note lines
run() { : > "${T}/out"; rec=x; doh_default "${1}" "${2}"; echo "${rec} $(wc -l < "${T}/out" | tr -d ' ')"; }

check "128 MB VM (105 MB usable): not recommended, with a note" "$(run "" 107520)" "0 2"
check "128 MB router (124 MB usable)" "$(run "" 126976)" "0 2"
check "just below the limit" "$(run "" 163839)" "0 2"
check "at the limit: recommended" "$(run "" 163840)" "1 0"
check "256 MB router" "$(run "" 247000)" "1 0"
check "another resolver set up: not recommended, no note" "$(run " unbound" 1000000)" "0 0"
DOH=1
check "asked for with --doh: no 'not installed' note" "$(run "" 107520)" "0 0"
DOH=
check "the installer asks it before the DoH question" \
	"$(grep -B1 'ask DOH "$rec" 0 "Install DoH proxies' "${R}" | grep -c 'doh_default "$others" "$mem_kb"')" "1"

### the DoH fallback service of an earlier build (never released) is removed by an upgrade
awk '/^remove_old_watch\(\) \{$/ { on = 1 } on { print } on && /^}$/ { exit }' "${R}" > "${T}/rw.sh"
[ -s "${T}/rw.sh" ] || { echo "FAIL can not extract remove_old_watch from ${R}"; exit 1; }
. "${T}/rw.sh"
step() { :; }
mkdir -p "${T}/cfg"
WATCH="${T}/old-init" CFG="${T}/cfg"
old() {
	printf '#!/bin/sh\necho "$1" >> "%s/calls"\nexit %s\n' "${T}" "${1}" > "${WATCH}"; chmod 755 "${WATCH}"
	: > "${CFG}/doh-watch.sh"; : > "${CFG}/doh-fallback-servers"; : > "${CFG}/global.conf"; : > "${T}/calls"; failed=''
}
left() { (cd "${CFG}" && ls | tr '\n' ' '); [ -e "${WATCH}" ] && echo init; }
old 0; remove_old_watch
check "turned off (it removes its dnsmasq setting itself), then deleted" "$(cat "${T}/calls") $(left) ${failed}" "off global.conf  "
old 1; remove_old_watch
check "'off' failed: files kept, reported" "$(left | tr '\n' ' ')${failed}" "doh-fallback-servers doh-watch.sh global.conf init  doh-fallback"
rm -f "${WATCH:?}"; : > "${T}/calls"; failed=''; remove_old_watch
check "not there: nothing" "$(cat "${T}/calls")${failed}" ""
check "the installer calls it before the lists are started" \
	"$(awk '/^remove_old_watch$/ { a = NR } /^	if start_blocking; then/ { b = NR } END { print (a && b && a < b) }' "${R}")" "1"
check "no DoH fallback option left" "$(grep -c -i 'doh_watch\|doh-watch --\|--doh-watch' "${R}" "${D}/../../install.sh" | tr '\n' ' ' | sed 's/[^ ]*://g')" "0 0 "

### lists are downloaded only once dnsmasq answers (an earlier step may have restarted it)
awk '/^start_blocking\(\) \{$/ { on = 1 } on { print } on && /^}$/ { exit }' "${R}" > "${T}/sb.sh"
[ -s "${T}/sb.sh" ] || { echo "FAIL can not extract start_blocking from ${R}"; exit 1; }
. "${T}/sb.sh"
dns_replies() { echo "wait $*" >> "${T}/order"; return "${WAIT_RV}"; }
printf '#!/bin/sh\necho "svc $1 dialogs=$DO_DIALOGS" >> "%s/order"\nexit "${SVC_RV:-0}"\n' "${T}" > "${T}/svc"; chmod +x "${T}/svc"
SVC="${T}/svc" port=5353
sb() { : > "${T}/order"; : > "${T}/out"; start_blocking; echo "${?} $(tr '\n' ';' < "${T}/order")$(grep -c WARNING "${T}/out")"; }
WAIT_RV=0
check "waits for dnsmasq on its port, then starts" "$(sb)" "0 wait 5353 30;svc start dialogs=0;0"
WAIT_RV=1
check "dnsmasq silent: warns and still starts" "$(sb)" "0 wait 5353 30;svc start dialogs=0;1"
WAIT_RV=0; export SVC_RV=1
check "a failed start is reported" "$(sb)" "1 wait 5353 30;svc start dialogs=0;0"
port=0
check "an instance without DNS is not waited for" "$(sb)" "1 svc start dialogs=0;0"
awk '/^dns_replies\(\) \{/ { on = 1 } on { print } on && /^}$/ { exit }' "${R}" > "${T}/dr.sh"
[ -s "${T}/dr.sh" ] || { echo "FAIL can not extract dns_replies from ${R}"; exit 1; }
. "${T}/dr.sh"
sleep() { :; }
nslookup() { echo q >> "${T}/q"; case "${NS}" in ok) return 0 ;; refused) echo "** server can't find localhost: REFUSED"; return 1 ;; *) echo ';; connection timed out; no servers could be reached'; return 1 ;; esac; }
dr() { : > "${T}/q"; NS="${1}"; dns_replies 53 3; echo "$? $(wc -l < "${T}/q" | tr -d ' ')"; }
check "a reply counts" "$(dr ok)" "0 1"
check "a refusal is a reply too (no hosts file)" "$(dr refused)" "0 1"
check "silence: tried that many times, then fails" "$(dr silent)" "1 3"
check "the installer starts the lists through it" "$(grep -c '^	if start_blocking; then' "${R}")" "1"

if [ "${fails}" = 0 ]
then echo "PASS ${n}/${n}"
else echo "FAIL ${fails}/${n}"; exit 1
fi
