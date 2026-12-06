#!/bin/sh
# Tests the glue of the native engine (abl-native.sh): when it is allowed to run, the index built instead of the dnsmasq
# text (native_gen_blockset), and the installation of the index with rollback and health check, against a real
# 'abl-engine serve' process. Needs the binary: ABL_ENGINE_BIN=<path> (CI builds an x86_64 one); skipped without it.
# usage: ABL_ENGINE_BIN=/path/abl-engine sh tests/test-native.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

B="$(cd "$(dirname "$0")/.." && pwd)"
[ -x "${ABL_ENGINE_BIN:-}" ] || { echo "SKIP: set ABL_ENGINE_BIN to an abl-engine binary that runs here"; exit 0; }
T="$(mktemp -d)" || exit 1
SPID=
cleanup() { [ -n "${SPID}" ] && kill "${SPID}" 2>/dev/null; rm -rf "${T}"; }
trap cleanup EXIT

luci_skip_dialogs=1 MSGS_DEST=/dev/null
export luci_skip_dialogs MSGS_DEST
. "${B}/adblock-lean" || exit 1
ABL_CFG_DIR="${T}/cfg" ABL_RUN_DIR="${T}/run" ABL_TMP_DIR="${T}/tmp" ABL_CURR_LOG_FILE="${T}/log"
AWK_CMD=awk SED_CMD=sed
for f in abl-lib.sh abl-process.sh abl-manage.sh abl-native.sh
do
	. "${B}/usr/lib/adblock-lean/${f}" || exit 1
done
LOG_CMD=true SET_IDS=01 NSLOOKUP_CMD=nslookup
ABL_ENGINE_IDXDIR="${T}/engine-idx" ABL_ENGINE_RUN="${T}/engine-run" ABL_ENGINE_SOCK="${T}/engine-run/ctl.sock" ABL_ENGINE_INDEX_PTR="${T}/cfg/native-index"
ABL_TEST_DOM_BASE=adblocklean-test.totallybogus
# dnsmasq's own config of this machine (a router, or a container where another test started dnsmasq) must not count here
mkdir -p "${T}/varetc"; ABL_DNSMASQ_CONFS="${T}/varetc/dnsmasq.conf.*"
mkdir -p "${ABL_CFG_DIR}" "${ABL_TMP_DIR}" "${ABL_ENGINE_RUN}" "${ABL_ENGINE_IDXDIR}" || exit 1
set_params 01 persist_mode=disable dmsq_instances=main

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"
}
BIN="${ABL_ENGINE_BIN}"

# ---- 1. when the native engine may run (uci faked by a table)
UCI_DNSMASQ_SECTIONS=1 UCI_NORESOLV=1 UCI_UPDATE=- UCI_SERVER="127.0.0.1#5359"
uci() {
	case "${1} ${2} ${3}" in
		"-q show dhcp") i=0; while [ ${i} -lt "${UCI_DNSMASQ_SECTIONS}" ]; do echo "dhcp.cfg0${i}=dnsmasq"; i=$((i+1)); done ;;
		"-q get dhcp.@dnsmasq[0].noresolv") echo "${UCI_NORESOLV}" ;;
		"-q get https-dns-proxy.config.dnsmasq_config_update") echo "${UCI_UPDATE}" ;;
		"-q get dhcp.@dnsmasq[0].server") echo "${UCI_SERVER}" ;;
	esac
}
why() { engine="${1:-native}" native_unusable_reason 2>&1; echo "rv=${?}"; }
check "all conditions met" "$(why)" "rv=0"
check "engine option dnsmasq" "$(why dnsmasq | tail -n1)" "rv=1"
printf '#!/bin/sh\ncase "$1" in --version) echo old ;; --api) echo 1 ;; esac\n' > "${T}/oldbin"; chmod +x "${T}/oldbin"
ABL_ENGINE_BIN="${T}/oldbin"; check "binary too old (API 1)" "$(why | tail -n1)" "rv=1"
ABL_ENGINE_BIN="${T}/nonexistent"
check "binary missing" "$(why | tail -n1)" "rv=1"
ABL_ENGINE_BIN="${BIN}"
SET_IDS="01 02"; check "two blocksets" "$(why | tail -n1)" "rv=1"; SET_IDS=01
UCI_DNSMASQ_SECTIONS=2; check "two dnsmasq sections" "$(why | tail -n1)" "rv=1"; UCI_DNSMASQ_SECTIONS=1
UCI_NORESOLV=0; check "noresolv off" "$(why | tail -n1)" "rv=1"; UCI_NORESOLV=1
UCI_UPDATE='*'; check "https-dns-proxy rewrites the list" "$(why | tail -n1)" "rv=1"; UCI_UPDATE=-
UCI_UPDATE=; check "https-dns-proxy absent is fine" "$(why | tail -n1)" "rv=0"; UCI_UPDATE=-
UCI_SERVER="127.0.0.1#5053 127.0.0.1#5054"; check "doh servers still listed (not applied)" "$(why | tail -n1)" "rv=1"
UCI_SERVER="/lan.example/10.0.0.1 127.0.0.1#5359"; check "domain servers beside the filter are fine" "$(why | tail -n1)" "rv=0"
UCI_SERVER="127.0.0.1#5359 8.8.8.8"; check "filter plus another server" "$(why | tail -n1)" "rv=1"; UCI_SERVER="127.0.0.1#5359"
NATIVE_STATE= engine=dnsmasq; native_active; check "native_active off for dnsmasq" "${?}" "1"
NATIVE_STATE= engine=native; native_active; check "native_active on" "${?}" "0"
NATIVE_STATE=1
# applied but not usable: the upstreams go back (the function is replaced here)
REVERTED=0; native_revert_upstreams() { REVERTED=1; }
ABL_ENGINE_UCI_SAVED="${T}/saved"; : > "${ABL_ENGINE_UCI_SAVED}"
NATIVE_STATE= engine=dnsmasq; native_active; check "applied + engine=dnsmasq: reverted" "${REVERTED}" "1"; REVERTED=0
NATIVE_STATE= engine=native UCI_NORESOLV=0; native_active; check "applied + not usable: reverted" "${REVERTED}" "1"
REVERTED=0; rm -f "${ABL_ENGINE_UCI_SAVED}"; UCI_NORESOLV=1
NATIVE_STATE= engine=native UCI_NORESOLV=0; native_active; check "not applied + not usable: nothing to revert" "${REVERTED}" "0"
UCI_NORESOLV=1; NATIVE_STATE=1

# ---- 2. native_gen_blockset: index instead of the dnsmasq text
mkdir -p "${T}/parts" "${T}/proc"
printf 'ads.test\ntrack.test\nshared.test\nallowed.test\n' > "${T}/parts/1"
printf 'shared.test\nonly2.test\nsub.keep.test\n' > "${T}/parts/2"
printf 'allowed.test\n' > "${T}/allow"
: > "${T}/keep"
print_set_parts() { for i in ${1}; do cat "${T}/parts/${i}"; done; }
job_get_params() { print_id="list:${1}"; } # the name of a list, for the companion file
gen() { # 1: whitelist_mode
	rm -rf "${T}/proc" "${ABL_ENGINE_IDXDIR}"/abl-index.*; mkdir -p "${T}/proc"
	set_id=01 proc_dir="${T}/proc" out_f="${T}/out.conf" deduplication=1 whitelist_mode="${1}" use_allowlist=1 \
	merged_allow_f="${T}/allow" adg_keep_f="${T}/keep" final_compr_or_cat_stdout=cat dedup_cmd_or_cat="sort -u -" \
	block_indexes="1 2" use_ipv4_blocklist= ipv4_block_indexes= \
		native_gen_blockset
}
gen 0; check "gen rv" "${?}" "0"
IDX="${ABL_ENGINE_IDXDIR}/abl-index.01"
check "index written as .new" "$([ -s "${IDX}.new" ] && echo yes)" "yes"
chk() { "${BIN}" check --index "${IDX}.new" "${1}"; }
check "listed name blocked" "$(chk ads.test)" "blocked"
check "subdomain of a listed name blocked" "$(chk x.ads.test)" "blocked"
check "name in both lists blocked" "$(chk shared.test)" "blocked"
check "allowed name is an exception" "$(chk allowed.test)" "allowed"
check "unlisted name" "$(chk other.test)" "unlisted"
check "canary blocked" "$(chk 01-nat-${ABL_TEST_DOM_BASE})" "blocked"
check "block_stats" "$(cat "${T}/proc/block_stats")" "5"
check "allow_stats" "$(cat "${T}/proc/allow_stats")" "1"
chk_l() { "${BIN}" check --index "${IDX}.new" --list "${1}"; }
check "companion file written" "$([ -s "${IDX}.new.src" ] && echo yes)" "yes"
check "the list of a name only in list 1" "$(chk_l ads.test)" "blocked list:1"
check "the list of a name only in list 2" "$(chk_l x.only2.test)" "blocked list:2"
check "a name in both: the first list" "$(chk_l shared.test)" "blocked list:1"
check "an exception has no list" "$(chk_l allowed.test)" "allowed"
cp "${IDX}.new.src" "${T}/keep.src"; printf x >> "${IDX}.new.src"
check "a damaged companion file is ignored" "$(chk_l ads.test)" "blocked"
cp "${T}/keep.src" "${IDX}.new.src"
check "uniq_stats lists unique counts" "$(sort "${T}/proc/uniq_stats" | tr '\n' ' ')" "1 3 2 2 "
check "dnsmasq file has the test domain" "$(grep -c "^address=/01-${ABL_TEST_DOM_BASE}/#\$" "${T}/out.conf")" "1"
check "dnsmasq file: no server line (the upstream is in uci)" "$(grep -c '^server=' "${T}/out.conf")" "0"
check "dnsmasq file: no cache, client subnet for the filter" "$(grep -c '^cache-size=0$\|^add-subnet=32,64$' "${T}/out.conf")" "2"
printf 'cache-size=1000\nno-resolv\n' > "${T}/varetc/dnsmasq.conf.test"
native_conf_has cache-size; check "own cache-size in dnsmasq's config is seen" "${?}" "0"
native_conf_has add-subnet; check "no add-subnet there" "${?}" "1"
rm -f "${T}/varetc/dnsmasq.conf.test"
gen 1; check "whitelist gen rv" "${?}" "0"
check "whitelist: unlisted name blocked by default" "$(chk zzz.test)" "blocked"

# ---- 3. installation of the index: swap, rollback, health
PORT=5398
set_params 01 persist_mode=disable
NS__main="127.0.0.1#${PORT}"
v() { printf '%s\n' "${@}" > "${T}/parts/1"; : > "${T}/parts/2"; : > "${T}/allow"; use_a=; }
gen2() { # builds <index>.new from the lines given
	rm -rf "${T}/proc"; mkdir -p "${T}/proc"; printf '%s\n' "${@}" > "${T}/parts/1"; : > "${T}/parts/2"
	set_id=01 proc_dir="${T}/proc" out_f="${T}/out.conf" deduplication=1 whitelist_mode=0 use_allowlist= merged_allow_f="${T}/allow" \
	adg_keep_f="${T}/keep" final_compr_or_cat_stdout=cat dedup_cmd_or_cat="sort -u -" block_indexes="1 2" use_ipv4_blocklist= \
		native_gen_blockset
}
gen2 one.test; check "gen v1" "${?}" "0"
# first install: no previous index; the filter is started by hand (the init script is not part of this test)
"${BIN}" sum "${IDX}.new" >/dev/null
cp "${IDX}.new" "${T}/v1.idx"; mv "${IDX}.new" "${IDX}"; mv "${IDX}.new.src" "${IDX}.src"
"${BIN}" serve --listen "127.0.0.1:${PORT}" --index "${IDX}" --upstream 127.0.0.1:9 --control "${ABL_ENGINE_SOCK}" \
	--marker "${T}/opening" --state "${T}/state" --leases "${T}/none" > "${T}/serve.log" 2>&1 &
SPID=${!}
i=0; while [ ${i} -lt 50 ] && ! [ -S "${ABL_ENGINE_SOCK}" ]; do sleep 1 2>/dev/null || :; i=$((i+1)); done
check "filter is up" "$([ -S "${ABL_ENGINE_SOCK}" ] && echo yes || cat "${T}/serve.log")" "yes"
blocked() { o="$(nslookup -port="${PORT}" -timeout=2 -retry=1 "${1}" 127.0.0.1 2>&1)"; case "${o}" in *NXDOMAIN*) echo blocked ;; *) echo "not-blocked: ${o}" ;; esac; }
nb() { case "${1}" in not-blocked*) echo not-blocked ;; *) echo "${1}" ;; esac; }
check "v1 blocks one.test" "$(blocked one.test)" "blocked"
native_health 01; check "health: filter runs this index and blocks the canary" "${?}" "0"

gen2 one.test two.test; native_swap_in 01; check "swap_in rv" "${?}" "0"
check "v2 blocks two.test at once (synchronous reload)" "$(blocked two.test)" "blocked"
check "the previous index is kept as .bk" "$(cmp -s "${IDX}.bk" "${T}/v1.idx" && echo same)" "same"
check "swap_in moved the companion file in" "$("${BIN}" check --index "${IDX}" --list two.test)" "blocked list:1"
check "the previous companion file is kept as .bk.src" "$("${BIN}" check --index "${IDX}.bk" 2>/dev/null; [ -f "${IDX}.bk.src" ] && echo kept)" "unlisted
kept"
check "pointer file for the init script" "$(cat "${ABL_ENGINE_INDEX_PTR}")" "${IDX}"
native_health 01; check "health after swap" "${?}" "0"
native_restore 01; check "restore rv" "${?}" "0"
check "after restore two.test is no longer blocked" "$(nb "$(blocked two.test)")" "not-blocked"
check "after restore one.test still blocked" "$(blocked one.test)" "blocked"
check "no .bk left after restore" "$([ -e "${IDX}.bk" ] && echo left || echo gone)" "gone"
check "restore brought the old companion file back" "$("${BIN}" check --index "${IDX}" --list one.test; [ -e "${IDX}.bk.src" ] && echo left)" "blocked list:1"

# stop: the filter forwards everything; the next swap (or resume) brings blocking back
ABL_ENGINE_UCI_SAVED="${T}/saved"; : > "${ABL_ENGINE_UCI_SAVED}"
native_pause; check "pause rv" "${?}" "0"
check "paused: one.test is not blocked" "$(nb "$(blocked one.test)")" "not-blocked"
check "pause file made" "$([ -e "$(native_pause_file)" ] && echo yes)" "yes"
native_resume; check "pause file removed" "$([ -e "$(native_pause_file)" ] && echo yes || echo no)" "no"
native_pause; : # again for the check below
native_resume; check "resume: blocked again" "$(blocked one.test)" "blocked"
native_pause; gen2 one.test; native_swap_in 01
check "a swap ends the pause" "$(blocked one.test)" "blocked"
rm -f "${ABL_ENGINE_UCI_SAVED}"
native_pause; check "not applied: pause does nothing" "${?}" "1"

# a retry in the same run must not lose the index that was in service: .bk is made only once
gen2 one.test three.test; native_swap_in 01
gen2 one.test four.test;  native_swap_in 01
check "second swap keeps the first backup" "$(cmp -s "${IDX}.bk" "${T}/v1.idx" && echo same)" "same"
native_restore 01
check "restore brings back the index from before the run" "$(cmp -s "${IDX}" "${T}/v1.idx" && echo same)" "same"
# a corrupt new index never reaches the filter
printf 'garbage' > "${IDX}.new"; native_swap_in 01; check "corrupt new index refused" "${?}" "1"
check "index in service untouched" "$(cmp -s "${IDX}" "${T}/v1.idx" && echo same)" "same"
check "the corrupt file is removed" "$([ -e "${IDX}.new" ] && echo left || echo gone)" "gone"
# health fails when the filter runs another index than the one on disk
gen2 one.test five.test; mv "${IDX}.new" "${IDX}"
native_health 01; check "health detects a stale filter" "${?}" "1"
native_drop_bk 01; check "drop_bk" "$(ls "${ABL_ENGINE_IDXDIR}" | grep -c '\.bk$')" "0"

# ---- 4. an unchanged dnsmasq file means no dnsmasq restart
printf 'address=/x/#\n' > "${T}/inst.conf"; set_params 01 install_path="${T}/inst.conf"
ABL_RUN_DIR="${T}/run"; mkdir -p "${ABL_RUN_DIR}"
get_md5() { eval "${1}=\"\$(md5sum \"\${2}\" | cut -d' ' -f1)\""; }
native_conf_unchanged 01; check "no note yet: changed" "${?}" "1"
native_note_conf 01; native_conf_unchanged 01; check "same file after a successful update: unchanged" "${?}" "0"
printf 'address=/y/#\n' > "${T}/inst.conf"; native_conf_unchanged 01; check "another file: changed" "${?}" "1"
NATIVE_STATE=0; native_note_conf 01; native_conf_unchanged 01; check "engine not active: changed" "${?}" "1"; NATIVE_STATE=1

[ "${fails}" = 0 ] && echo "PASS ${n}/${n}" || echo "FAIL ${fails}/${n}"
[ "${fails}" = 0 ]
