#!/bin/sh
# Tests the check that lets adblock-lean leave dnsmasq running at boot when the early boot script already gave it the
# persistent blockset (is_boot_loaded, same_as_boot_cs in abl-manage.sh), so DNS is not interrupted a second time.
# Runs on OpenWrt (a router or the rootfs container), works only in its own temporary directory.
# usage: sh tests/test-boot-load.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

B="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T}"' EXIT

luci_skip_dialogs=1 MSGS_DEST=/dev/null
export luci_skip_dialogs MSGS_DEST
shutdown() { stop; } # as in /etc/rc.common, which the init script may override
. "${B}/adblock-lean" || exit 1
ABL_CFG_DIR="${T}/cfg" ABL_RUN_DIR="${T}/run" ABL_TMP_DIR="${T}/tmp" ABL_CURR_LOG_FILE="${T}/log"
AWK_CMD=awk SED_CMD=sed MD5_CMD=md5sum
for f in abl-lib.sh abl-process.sh abl-manage.sh
do
	. "${B}/usr/lib/adblock-lean/${f}" || exit 1
done
LOG_CMD=true SET_IDS=01
P="${T}/persist" CD1="${T}/cd1" CD2="${T}/cd2"
mkdir -p "${ABL_CFG_DIR}" "${P}" "${CD1}" "${CD2}" || exit 1

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"
}

F="${P}/abl-blockset-01.gz"
CS="conf-script=\"busybox zcat ${F} && exit 0; exit 0\""
printf 'blockset\n' > "${F}"
MD5="$(md5sum "${F}" | cut -d' ' -f1)"
printf '#conf_dirs: %s %s\n#file: %s\n#md5: %s\n%s\n' "${CD1}" "${CD2}" "${F}" "${MD5}" "${CS}" > "${ABL_CFG_DIR}/boot-cs.01"

# 1: ABL_INIT_ACT 2: run_state 3: install_path
loaded() {
	ABL_INIT_ACT="${1}"
	set_params 01 run_state="${2}" install_path="${3}" cur_persist_path="${F}"
	is_boot_loaded 01 && echo yes || echo no
}

check "boot, loaded by the early script, same file" "$(loaded boot 0 "${F}")" yes
check "not at boot" "$(loaded start 0 "${F}")" no
check "not running (early script skipped it)" "$(loaded boot 1 "${F}")" no
check "another install path" "$(loaded boot 0 "${T}/run/abl-blockset-01.gz")" no
printf 'changed\n' > "${F}"
check "file changed since the early script loaded it" "$(loaded boot 0 "${F}")" no
printf 'blockset\n' > "${F}"
mv "${ABL_CFG_DIR}/boot-cs.01" "${T}/boot-cs.saved"
check "no boot-cs" "$(loaded boot 0 "${F}")" no
mv "${T}/boot-cs.saved" "${ABL_CFG_DIR}/boot-cs.01"

same() { same_as_boot_cs 01 "${1}" && echo yes || echo no; }
printf '%s\n' "${CS}" > "${CD1}/${CS_BASE_FNAME}.01"
printf '%s\n' "${CS}" > "${CD2}/${CS_BASE_FNAME}.01"
check "conf-script in both conf-dirs is the early one" "$(same "${CD1} ${CD2}")" yes
printf '%s\n' "${CS} " > "${CD2}/${CS_BASE_FNAME}.01"
check "conf-script differs in one conf-dir" "$(same "${CD1} ${CD2}")" no
rm -f "${CD2}/${CS_BASE_FNAME}.01"
check "conf-script missing in one conf-dir" "$(same "${CD1} ${CD2}")" no
check "no conf-dirs" "$(same "")" no

### loaded_at_boot: whether dnsmasq can be left running after the install

SET_IDS="01 02"
printf '%s\n' "${CS}" > "${CD1}/${CS_BASE_FNAME}.01"
printf '%s\n' "${CS}" > "${CD2}/${CS_BASE_FNAME}.01"
cp "${ABL_CFG_DIR}/boot-cs.01" "${ABL_CFG_DIR}/boot-cs.02"
printf '%s\n' "${CS}" > "${CD1}/${CS_BASE_FNAME}.02"
set_params 01 conf_dirs="${CD1} ${CD2}" run_state=0
set_params 02 conf_dirs="${CD1}" run_state=0

# 1: installed IDs 2: those loaded at boot; prints the decision, the output var and the run states
lab() {
	set_params "01 02" run_state=0
	loaded_at_boot ok "${1}" "${2}" && r=skip || r=restart
	get_params 01 s1=run_state
	get_params 02 s2=run_state
	echo "${r} [${ok}] ${s1}${s2}"
}

DMSQ_TOUCHED=
check "all loaded at boot, same conf-scripts: no restart, run state 2" "$(lab "01 02" "01 02")" "skip [01 02] 22"
check "one installed blockset not loaded at boot: restart" "$(lab "01 02" "01")" "restart [] 00"
printf '%s\n' "${CS} " > "${CD1}/${CS_BASE_FNAME}.02"
check "conf-script changed since boot: restart" "$(lab "01 02" "01 02")" "restart [] 00"
printf '%s\n' "${CS}" > "${CD1}/${CS_BASE_FNAME}.02"
DMSQ_TOUCHED=1
check "dnsmasq stopped or restarted after the conf-scripts were removed: restart" "$(lab "01" "01")" "restart [] 00"
DMSQ_TOUCHED=
check "nothing installed: no decision" "$(lab "" "01")" "restart [] 00"

# the flag is set by every dnsmasq stop/restart
DMSQ_TOUCHED=
dmsq_stop_restart_shared restart "" _ _ >/dev/null 2>&1
check "dmsq_stop_restart_shared sets DMSQ_TOUCHED" "${DMSQ_TOUCHED}" 1

# the calls in place (try_install_blocksets, do_start)
body="$(awk '/^try_install_blocksets\(\)/ { on = 1 } on { print } on && /^}/ { exit }' "${B}/usr/lib/adblock-lean/abl-manage.sh")"
check "try_install_blocksets: boot-loaded blocksets are not stopped" \
	"$(printf '%s\n' "${body}" | grep -c 'is_boot_loaded "${set_id}" && { add2list boot_loaded_ids "${set_id}"; continue; }')" 1
check "try_install_blocksets: restart unless loaded_at_boot" \
	"$(printf '%s\n' "${body}" | grep -A12 'loaded_at_boot dmsq_ok_ids "${installed_ids}" "${boot_loaded_ids}"' | grep -c 'restart_dnsmasq 2 dmsq_ok_ids')" 1
check "try_install_blocksets: a blockset inactive after the skip gets one restart and a second check" \
	"$(printf '%s\n' "${body}" | grep -A8 '\[ -n "${inactive_ids}" \] &&' | grep -c -e 'restart_dnsmasq 2 dmsq_ok_ids' -e 'check_active_blocksets active_ids')" 2
check "do_start clears DMSQ_TOUCHED right after removing the conf-scripts" \
	"$(grep -A3 '^	rm_conf_scripts "${set_ids}"$' "${B}/adblock-lean" | grep -c '^	DMSQ_TOUCHED=$')" 1

# at shutdown dnsmasq is about to go too: a stop would only take the blocklist away and restart dnsmasq without it,
# so it answers unfiltered until the system kills it
stop() { echo stopped; }
do_stop() { echo stopped; }
restart_dnsmasq() { echo restarted; }
check "shutdown leaves filtering and dnsmasq alone" "$(shutdown 2>&1)" ""

if [ "${fails}" = 0 ]
then echo "PASS ${n}/${n}"
else echo "FAIL ${fails}/${n}"; exit 1
fi
