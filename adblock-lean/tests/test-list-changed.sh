#!/bin/sh
# Tests the date when each downloaded list last changed (save_list_changed in abl-process.sh): kept while the content is
# the same, renewed when it changes, local lists left out, lines of lists gone from list-status dropped, the file not
# rewritten when nothing changed. Runs on OpenWrt (a router or the rootfs container), only in its own temporary directory.
# usage: sh tests/test-list-changed.sh   Prints one line per failed check and 'PASS n/n' or 'FAIL k/n'; exit 0 only on PASS.
B="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T:?}"' EXIT
luci_skip_dialogs=1 MSGS_DEST=/dev/null
export luci_skip_dialogs MSGS_DEST
. "${B}/adblock-lean" || exit 1
ABL_CFG_DIR="${T}/cfg" ABL_RUN_DIR="${T}/run" ABL_TMP_DIR="${T}/tmp" ABL_CURR_LOG_FILE="${T}/log"
for f in abl-lib.sh abl-process.sh; do . "${B}/usr/lib/adblock-lean/${f}" || exit 1; done
[ "${LIST_CHANGED_F}" = "${T}/cfg/list-changed" ] && [ "${PROCESSED_PARTS_DIR}" = "${T}/tmp/blockset_parts" ] ||
	{ echo "FAIL unsafe or missing paths: ${LIST_CHANGED_F} ${PROCESSED_PARTS_DIR}"; exit 1; }
mkdir -p "${ABL_CFG_DIR}" "${PROCESSED_PARTS_DIR}" || exit 1
LOG_CMD=true AWK_CMD=awk SED_CMD=sed CAT_CMD=cat INTERM_COMPR_EXT='' PART_EXTR_OR_CAT_STDOUT=cat
set -f
job_get_params() { eval "print_id=\"\${ID_${1}}\""; }
ID_1=hagezi:tif ID_2=https://lists.invalid/a.txt ID_3=/etc/adblock-lean/local-blocklist-01 ID_4=hagezi:failed
n=0 fails=0
check() { n=$((n+1)); [ "${2}" = "${3}" ] && return 0; fails=$((fails+1)); printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"; }
part() { # 1: index, 2: content ('' = failed list)
	if [ -n "${2}" ]; then printf '%s\n' "${2}" > "${PROCESSED_PARTS_DIR}/part_${1}"; echo "1 10" > "${PROCESSED_PARTS_DIR}/${1}_stats"
	else rm -f "${PROCESSED_PARTS_DIR}/part_${1}"; echo FAIL > "${PROCESSED_PARTS_DIR}/${1}_stats"; fi
}
status() { printf 'run 1 1\n'; for id in "$@"; do printf 'list ok 1 1 10 - %s\n' "${id}"; done; }
at() { awk -v n="$1" '$1 == n { print $3 }' "${LIST_CHANGED_F}"; }
date() { [ "$1" = +%s ] && echo "${NOW}" || command date "$@"; }

NOW=1000; status hagezi:tif https://lists.invalid/a.txt hagezi:failed > "${LIST_STATUS_F}"
part 1 a.com; part 2 b.com; part 3 c.com; part 4 ''
save_list_changed "1 2 3 4"
check "first run: downloaded lists get today" "$(cut -d' ' -f1,3 "${LIST_CHANGED_F}" | tr '\n' ';')" "hagezi:tif 1000;https://lists.invalid/a.txt 1000;"
check "md5 recorded" "$(awk '$1 == "hagezi:tif" { print length($2) }' "${LIST_CHANGED_F}")" "32"
NOW=2000; part 1 a.com; part 2 b.com
touch -d '2000-01-01' "${LIST_CHANGED_F}" 2>/dev/null; m0="$(stat -c %Y "${LIST_CHANGED_F}" 2>/dev/null)"
save_list_changed "1 2"
check "same content: date kept" "$(at hagezi:tif) $(at https://lists.invalid/a.txt)" "1000 1000"
check "nothing changed: file not rewritten" "$(stat -c %Y "${LIST_CHANGED_F}" 2>/dev/null)" "${m0}"
NOW=3000; part 1 a.com; part 2 "b.com
d.com"
save_list_changed "1 2"
check "changed content: new date, the other kept" "$(at hagezi:tif) $(at https://lists.invalid/a.txt)" "1000 3000"
NOW=4000; part 1 ''; part 2 b.com
save_list_changed "1 2"
check "a failed download keeps the record" "$(at hagezi:tif)" "1000"
status https://lists.invalid/a.txt > "${LIST_STATUS_F}"
NOW=5000; save_list_changed "2"
check "a list gone from list-status is dropped" "$(at hagezi:tif)" ""
check "  the other stays" "$(at https://lists.invalid/a.txt)" "4000"
if [ "${fails}" = 0 ]; then echo "PASS ${n}/${n}"; else echo "FAIL ${fails}/${n}"; exit 1; fi
