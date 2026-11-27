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

### an installed DoH fallback keeps its state on an upgrade without the option
awk '/^watch_default\(\) \{$/ { on = 1 } on { print } on && /^}$/ { exit }' "${R}" > "${T}/w.sh"
[ -s "${T}/w.sh" ] || { echo "can not extract watch_default from ${R}"; exit 1; }
. "${T}/w.sh"
printf '#!/bin/sh\n[ -f "%s/on" ]\n' "${T}" > "${T}/watch"; chmod +x "${T}/watch"
WATCH="${T}/watch"
wd() { DOH_WATCH="${1}"; watch_default; echo "${DOH_WATCH}"; }
: > "${T}/on"
check "enabled fallback, no option: stays on" "$(wd "")" "1"
check "--no-doh-watch wins" "$(wd 0)" "0"
rm -f "${T}/on"
check "turned off by the user, no option: stays off" "$(wd "")" "keep"
check "--doh-watch turns it on again" "$(wd 1)" "1"

### an update copies the fallback's files and leaves its init script executable
awk '/^watch_files\(\) \{$/ { on = 1 } on { print } on && /^}$/ { exit }' "${R}" > "${T}/wf.sh"
[ -s "${T}/wf.sh" ] || { echo "can not extract watch_files from ${R}"; exit 1; }
. "${T}/wf.sh"
mkdir -p "${T}/stage/adblock-lean/etc/adblock-lean" "${T}/cfg"
echo script > "${T}/stage/adblock-lean/etc/adblock-lean/doh-watch.sh"
echo init > "${T}/stage/adblock-lean/etc/adblock-lean/doh-watch.init"
chmod 644 "${T}/stage/adblock-lean/etc/adblock-lean/doh-watch.init"
STAGE="${T}/stage" CFG="${T}/cfg" WATCH="${T}/installed-init"
echo old > "${WATCH}"; chmod 755 "${WATCH}"
watch_files
check "files updated, init script executable" "$(cat "${WATCH}" "${CFG}/doh-watch.sh" | tr '\n' ' ')$([ -x "${WATCH}" ] && echo exec)" "init script exec"
check "both install branches use it" "$(grep -c -e '^	if watch_files; then' -e '^	watch_files && "$WATCH" enable' "${R}")" "2"

if [ "${fails}" = 0 ]
then echo "PASS ${n}/${n}"
else echo "FAIL ${fails}/${n}"; exit 1
fi
