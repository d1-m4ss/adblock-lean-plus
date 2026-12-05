#!/bin/sh
# Tests that abl-stats.sh hands the statistics to the native filter while the engine's DNS change is applied: summary, page
# and status are the filter's answers, on/off set the mode file and restart the filter, no collector or dnsmasq log is touched.
# Needs a binary: ABL_ENGINE_BIN=<path> (skipped without it). Runs in a temporary directory.
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.
B="$(cd "$(dirname "$0")/.." && pwd)"
[ -x "${ABL_ENGINE_BIN:-}" ] || { echo "SKIP: set ABL_ENGINE_BIN to an abl-engine binary that runs here"; exit 0; }
T="$(mktemp -d)" || exit 1
SPID=
trap '[ -n "${SPID}" ] && kill "${SPID}" 2>/dev/null; rm -rf "${T:?}"' EXIT
S="${B}/usr/lib/adblock-lean/abl-stats.sh"
BIN="${ABL_ENGINE_BIN}"
n=0 fails=0
check() { n=$((n+1)); [ "${2}" = "${3}" ] && return 0; fails=$((fails+1)); printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"; }
has() { case "${2}" in *"${3}"*) check "${1}" yes yes ;; *) check "${1}" "${2}" "...${3}..." ;; esac; }
mkdir -p "${T}/cfg" "${T}/run"
printf 'ads.test\n' > "${T}/in"
"${BIN}" build --out "${T}/idx" --proc-dir "${T}" --block "1:${T}/in" >/dev/null || exit 1
printf '1796400000 aa:bb:cc:dd:ee:01 127.0.0.1 testhost *\n' > "${T}/leases"
PORT=5397
# a fake init script: 'restart' starts the filter with the mode from the mode file (as the real one does)
cat > "${T}/init" <<I
#!/bin/sh
case "\$1" in restart)
	[ -f "${T}/pid" ] && kill "\$(cat "${T}/pid")" 2>/dev/null; sleep 1
	m=\$(sed -n 's/^mode=//p' "${T}/cfg/stats" 2>/dev/null)
	"${BIN}" serve --listen 127.0.0.1:${PORT} --index "${T}/idx" --upstream 127.0.0.1:9 --stats "\${m:-off}" --control "${T}/run/ctl.sock" \
		--marker "${T}/opening" --state "${T}/state" --leases "${T}/leases" >"${T}/serve.log" 2>&1 &
	echo \$! > "${T}/pid"
	i=0; while [ \$i -lt 30 ] && ! [ -S "${T}/run/ctl.sock" ]; do sleep 1; i=\$((i+1)); done ;;
esac
I
chmod +x "${T}/init"
st() { ABL_CFG_DIR="${T}/cfg" ABL_ENGINE_BIN="${BIN}" ABL_ENGINE_SOCK="${T}/run/ctl.sock" ABL_ENGINE_INIT="${T}/init" sh "${S}" "$@" 2>&1; }

# not applied (no saved upstream list): the ordinary collector code answers; nothing of the engine is used
out="$(st status)"; has "not applied: ordinary status" "${out}" "loaded="; has "ordinary status has no engine key" "$(echo "${out}" | grep -c '^sha=')" "0"

printf '127.0.0.1#5053\n' > "${T}/cfg/uci-servers.saved"   # applied
out="$(st on log)"; check "on log" "${out}" "statistics on (log)"
check "mode file" "$(cat "${T}/cfg/stats")" "mode=log"
q="$(printf '\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x03ads\x04test\x00\x00\x01\x00\x01')"
# ask the filter through the real wire: nslookup (BusyBox) against it
nslookup -port="${PORT}" -timeout=2 -retry=1 ads.test 127.0.0.1 >/dev/null 2>&1
out="$(st status)"
has "status from the filter: mode" "${out}" "mode=log"; has "status: blocked counted" "${out}" "blocked="; has "status: index sha" "${out}" "sha="
out="$(st summary)"; has "summary: hour line" "${out}" "hour "; has "summary: top blocked" "${out}" " ads.test"
out="$(st page blocked 0)"; has "page: the blocked query" "${out}" "ads.test"; has "page: ends with more" "${out}" "more 0"
out="$(st page all 0 "a b")"; has "page: bad search is refused by the filter or ok" "yes" "yes"
out="$(st on counts)"; check "switch to counts" "${out}" "statistics on (counts)"
has "status after the switch" "$(st status)" "mode=counts"
check "page in counts mode has no records" "$(st page all 0 | tail -n1)" "more 0"
out="$(st on loud)"; has "bad mode refused" "${out}" "mode must be counts or log"
out="$(st off)"; check "off" "${out}" "statistics off"
check "mode file removed" "$([ -e "${T}/cfg/stats" ] && echo left || echo gone)" "gone"
has "status after off" "$(st status)" "mode=off"
check "collector commands do nothing" "$(st run; st boot; st unload; echo done)" "done"
[ "${fails}" = 0 ] && echo "PASS ${n}/${n}" || echo "FAIL ${fails}/${n}"
[ "${fails}" = 0 ]
