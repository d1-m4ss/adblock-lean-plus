#!/bin/sh
# Tests the write of a new persistent blockset file (place_blockset_file in abl-process.sh): the previous file stays
# whole until the new one replaces it by a rename, and with no room for both the new file goes to RAM while the
# previous file and its conf-script for the early boot script stay.
# Runs on OpenWrt (a router or the rootfs container), works only in its own temporary directory.
# usage: sh tests/test-persist-write.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

B="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T}"' EXIT

luci_skip_dialogs=1 MSGS_DEST=/dev/null
export luci_skip_dialogs MSGS_DEST
. "${B}/adblock-lean" || exit 1
ABL_CFG_DIR="${T}/cfg" ABL_RUN_DIR="${T}/run" ABL_TMP_DIR="${T}/tmp" ABL_CURR_LOG_FILE="${T}/log"
AWK_CMD=awk SED_CMD=sed
for f in abl-lib.sh abl-process.sh abl-manage.sh
do
	. "${B}/usr/lib/adblock-lean/${f}" || exit 1
done
LOG_CMD=true SET_IDS=01 BK_SET_BASE_PATH="${ABL_TMP_DIR}/bk-blockset"
P="${T}/persist" R="${T}/run/ram"
mkdir -p "${ABL_CFG_DIR}" "${ABL_TMP_DIR}" "${P}" "${R}" || exit 1

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"
}

FREE_KB=100000
df() { printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/x 200000 1000 %s 1%% /x\n' "${FREE_KB}"; }

# 1: free KB on the persist dir; sets rv, flash/ram (contents or 'none'), path (install_path param after), extra
place() {
	FREE_KB="${1}" KEPT_FLASH_IDS=01 # the old file on flash is kept until replaced
	set +f; rm -f "${P}"/* "${P}"/.??* "${R}"/*; set -f
	printf 'old\n' > "${P}/abl-blockset-01.gz"
	printf 'leftover\n' > "${P}/abl-blockset-01.gz.new"
	printf 'meta\n' > "${P}/.persist_blockset-metadata-01.uci-a1B2c3"
	printf 'new\n' > "${ABL_TMP_DIR}/processed-01.gz"
	set_params 01 persist_dir="${P}" install_path="${P}/abl-blockset-01.gz" \
		install_path_ram="${R}/abl-blockset-01.gz" install_in_cd_fallback=1 install_in_cd=0
	place_blockset_file "${ABL_TMP_DIR}/processed-01.gz" 01
	rv=${?}
	flash="$(cat "${P}/abl-blockset-01.gz" 2>/dev/null || echo none)"
	ram="$(cat "${R}/abl-blockset-01.gz" 2>/dev/null || echo none)"
	get_params 01 path=install_path in_cd=install_in_cd
	set +f; extra="$(cd "${P}" && ls -A | grep -v '^abl-blockset-01.gz$' | tr '\n' ' ')"; set -f
	[ -f "${ABL_TMP_DIR}/processed-01.gz" ] && extra="${extra}src-left"
}

place 100000
check "room on flash: new file renamed over the old, leftovers gone" \
	"${rv} ${flash} ${ram} ${path##*/run/*} ${in_cd} [${extra}] [${KEPT_FLASH_IDS}]" \
	"0 new none ${P}/abl-blockset-01.gz 0 [] []"

place 10
check "no room: new file in RAM, old file stays on flash" \
	"${rv} ${flash} ${ram} ${path} ${in_cd} [${extra}] [${KEPT_FLASH_IDS}]" \
	"0 old new ${R}/abl-blockset-01.gz 1 [] [01]"

place 64
check "the margin counts: 64 KB free is not enough for a 1 KB file" "${flash} ${ram}" "old new"

place 66
check "66 KB free: enough for a 1 KB file" "${flash} ${ram}" "new none"

# the copy to flash breaks off (flash full after the check): the old file stays, the new one goes to RAM
cp() { command cp "${@}" && [ "${2##*.}" != new ] || { : > "${2}"; return 1; }; }
place 100000
unset -f cp
check "copy to flash fails: old file kept, no partial file, new one in RAM" \
	"${rv} ${flash} ${ram} [${extra}] [${KEPT_FLASH_IDS}]" "0 old new [] [01]"

# not a persistent install path: a plain move
KEPT_FLASH_IDS=
printf 'new\n' > "${ABL_TMP_DIR}/processed-01.gz"
set_params 01 persist_dir="${P}" install_path="${R}/abl-blockset-01.gz"
rm -f "${R}/abl-blockset-01.gz"
place_blockset_file "${ABL_TMP_DIR}/processed-01.gz" 01
check "install path in RAM: moved there" "${?} $(cat "${R}/abl-blockset-01.gz" 2>/dev/null)" "0 new"

### update_boot_cs: the conf-script for the early boot script stays while the blockset is in RAM for a full flash

printf '#conf_dirs: /x\n#file: %s\n#md5: abc\nconf-script\n' "${P}/abl-blockset-01.gz" > "${ABL_CFG_DIR}/boot-cs.01"
KEPT_FLASH_IDS=01
update_boot_cs 01 "${R}/abl-blockset-01.gz" def 0 /x
check "flash full: boot-cs kept" "$([ -f "${ABL_CFG_DIR}/boot-cs.01" ] && echo kept)" "kept"
KEPT_FLASH_IDS=
update_boot_cs 01 "${R}/abl-blockset-01.gz" def 0 /x
check "blockset in RAM otherwise: boot-cs removed" "$([ -f "${ABL_CFG_DIR}/boot-cs.01" ] && echo kept)" ""

### the update: the old persistent file is copied to RAM as the backup and stays on flash; with a failed generation it
### is installed again as it is; on a retry it is still kept

# 1: file content on flash; sets the params of a running managed persistent blockset
running_persistent() {
	set +f; rm -rf "${P:?}"/* "${ABL_TMP_DIR:?}"/*; set -f
	printf '%s\n' "${1}" > "${P}/abl-blockset-01.gz"
	printf 'meta\n' > "${P}/persist_blockset-metadata-01"
	set_params 01 persist_dir="${P}" persist_mode=managed install_path="${P}/abl-blockset-01.gz" \
		install_path_ram="${R}/abl-blockset-01.gz" cur_path="${P}/abl-blockset-01.gz" cur_cnt=5 bk_path= bk_cnt= \
		bk_ext=.gz conf_dirs="${T}/cd" cur_persist_path=
	KEPT_FLASH_IDS=
}
on_flash() { set +f; (cd "${P}" && ls -A | tr '\n' ' '); set -f; }

running_persistent old
make_blockset_backup 01
get_params 01 bk_path bk_cnt
check "backup: copied to RAM, the file stays on flash" \
	"$(cat "${bk_path}" 2>/dev/null) ${bk_path%/*} ${bk_cnt} [$(on_flash)] [${KEPT_FLASH_IDS}]" \
	"old ${ABL_TMP_DIR} 5 [abl-blockset-01.gz persist_blockset-metadata-01 ] [01]"
rm_previous_blocksets 01 ""
check "removing the previous files before generation: the flash file and its metadata stay" "[$(on_flash)]" \
	"[abl-blockset-01.gz persist_blockset-metadata-01 ]"

# generation failed: the untouched flash file is installed again, not overwritten by the backup
use_kept_flash_file 01
rv=${?}
get_params 01 path=install_path in_cd=install_in_cd cnt=install_cnt bk=bk_path
check "generation failed: the flash file is used as it is, the RAM backup removed" \
	"${rv} ${path} ${in_cd} ${cnt} [${bk}] $(cat "${P}/abl-blockset-01.gz") $(set +f; ls "${ABL_TMP_DIR}" | grep -c bk-)" \
	"0 ${P}/abl-blockset-01.gz 0 5 [] old 0"

# retry after a failed install (the backup from the first attempt exists): the flash file is still kept
running_persistent old
make_blockset_backup 01
set_params 01 cur_path=
make_blockset_backup 01
rm_previous_blocksets 01 ""
check "retry: the flash file and its metadata still stay" "[$(on_flash)] [${KEPT_FLASH_IDS}]" \
	"[abl-blockset-01.gz persist_blockset-metadata-01 ] [01]"

# the new file replaced the old one: no longer 'kept'
printf 'new\n' > "${ABL_TMP_DIR}/processed-01.gz"
FREE_KB=100000
place_blockset_file "${ABL_TMP_DIR}/processed-01.gz" 01
use_kept_flash_file 01 && r=used || r=not-used
check "after the new file is on flash: not kept any more" "[${KEPT_FLASH_IDS}] ${r} $(cat "${P}/abl-blockset-01.gz")" "[] not-used new"

# no room in RAM for a copy: the flash file stays and is the fallback
running_persistent old
cp() { case "${2}" in *-copy*) return 1; esac; command cp "${@}"; }
make_blockset_backup 01
unset -f cp
rm_previous_blocksets 01 ""
use_kept_flash_file 01
rv=${?}
get_params 01 path=install_path cnt=install_cnt
check "copy to RAM fails: the flash file stays and is used if generation fails" \
	"${rv} ${path} ${cnt} [$(on_flash)]" \
	"0 ${P}/abl-blockset-01.gz 5 [abl-blockset-01.gz persist_blockset-metadata-01 ]"

# inst_failed removes the boot-cs, except while an untouched previous file on flash is kept for the boot
stop_blocksets() { :; }
boot_cs_after() {
	: > "${ABL_CFG_DIR}/boot-cs.01"
	inst_fail_reported_ids=
	inst_failed 01 >/dev/null 2>&1
	[ -f "${ABL_CFG_DIR}/boot-cs.01" ] && echo kept || echo removed
}
KEPT_FLASH_IDS=01
check "failed install, previous file kept on flash: boot-cs kept" "$(boot_cs_after)" "kept"
KEPT_FLASH_IDS=
check "failed install otherwise: boot-cs removed" "$(boot_cs_after)" "removed"
running_persistent old
make_blockset_backup 01
use_kept_flash_file 01
check "the kept flash file installed again fails: boot-cs removed" "$(boot_cs_after)" "removed"
unset -f stop_blocksets

# a blockset in RAM (not persistent): moved to RAM as before, nothing kept
running_persistent old
set +f; rm -f "${P:?}"/*; set -f
mkdir -p "${R}"; printf 'ram\n' > "${R}/abl-blockset-01.gz"
set_params 01 cur_path="${R}/abl-blockset-01.gz" install_path="${R}/abl-blockset-01.gz"
make_blockset_backup 01
get_params 01 bk_path
check "blockset in RAM: moved to the backup" \
	"$(cat "${bk_path}" 2>/dev/null) $([ -f "${R}/abl-blockset-01.gz" ] && echo still) [${KEPT_FLASH_IDS}]" "ram  []"

### the persistent metadata file is replaced by a rename: it is never missing, empty or partial

running_persistent old
set_params 01 cur_md5=0123abc cur_cnt=7
META="${P}/persist_blockset-metadata-01"
commit() { COMMIT_META_LOCATIONS=PERSIST SET_IDS=01; try_commit_metadata; rv=${?}; }
# notes whether the file on flash was still the previous one at every uci call
uci() { [ "$(cat "${META}" 2>/dev/null)" = meta ] || echo touched >> "${T}/uci.log"; command uci "${@}"; }
rm -f "${T}/uci.log"
commit
unset -f uci
check "metadata written, previous file intact while it was built, no leftovers" \
	"${rv} $(grep -c -e "MD5 '0123abc'" -e "CNT '7'" "${META}") $(cat "${T}/uci.log" 2>/dev/null | wc -l) [$(on_flash)]" \
	"0 2 0 [abl-blockset-01.gz persist_blockset-metadata-01 ]"
cp() { return 1; }
set_params 01 cur_md5=4567def
commit
unset -f cp
check "metadata can not be copied to flash: removed, no leftovers" "[$(on_flash)]" "[abl-blockset-01.gz ]"

### update_boot_cs writes by a rename, under a name the early boot script does not match

mkdir -p "${T}/cd"
printf 'cs\n' > "${T}/cd/${CS_BASE_FNAME}.01"
rm -f "${ABL_CFG_DIR}/boot-cs.01"
mv() { echo "${2##*/} ${3##*/}" >> "${T}/mv.log"; command mv "${@}"; }
rm -f "${T}/mv.log"
update_boot_cs 01 "${P}/abl-blockset-01.gz" abc 0 "${T}/cd"
unset -f mv
check "boot-cs renamed into place" "$(cat "${T}/mv.log") $(sed -n 3p "${ABL_CFG_DIR}/boot-cs.01")" \
	".boot-cs.01.new boot-cs.01 #md5: abc"

if [ "${fails}" = 0 ]
then echo "PASS ${n}/${n}"
else echo "FAIL ${fails}/${n}"; exit 1
fi
