#!/bin/sh
# Tests the per-list figures the engine keeps on flash for the web interface (note_list_figures, save_list_figures
# in abl-process.sh). Runs on OpenWrt (a router or the rootfs container), works only in its own temporary directory.
# usage: sh tests/test-list-figures.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

B="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T:?}"' EXIT

luci_skip_dialogs=1 MSGS_DEST=/dev/null
export luci_skip_dialogs MSGS_DEST
. "${B}/adblock-lean" || exit 1
ABL_CFG_DIR="${T}/cfg" ABL_RUN_DIR="${T}/run" ABL_TMP_DIR="${T}/tmp" ABL_CURR_LOG_FILE="${T}/log"
for f in abl-lib.sh abl-process.sh
do
	. "${B}/usr/lib/adblock-lean/${f}" || exit 1
done
[ "${LIST_FIGURES_F}" = "${T}/cfg/list-figures" ] && [ "${PROCESSED_PARTS_DIR}" = "${T}/tmp/blockset_parts" ] ||
	{ echo "FAIL unsafe or missing paths: ${LIST_FIGURES_F} ${PROCESSED_PARTS_DIR}"; exit 1; }
mkdir -p "${ABL_CFG_DIR}" "${PROCESSED_PARTS_DIR}" || exit 1
LOG_CMD=true AWK_CMD=awk SED_CMD=sed CAT_CMD=cat
set -f

job_get_params() { eval "print_id=\"\${ID_${1}}\""; }
ID_1=hagezi:tif ID_2=https://lists.invalid/a.txt ID_3=/etc/adblock-lean/local-allowlist-01 ID_4=hagezi:failed
echo "1116351 20027801" > "${PROCESSED_PARTS_DIR}/1_stats"
echo "1043 16149" > "${PROCESSED_PARTS_DIR}/2_stats"
echo "0 0" > "${PROCESSED_PARTS_DIR}/3_stats"
echo "FAIL" > "${PROCESSED_PARTS_DIR}/4_stats"
printf '1 969185\n' > "${T}/uniq"

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "$(printf %s "${3}" | tr '\n' ' ')" "$(printf %s "${2}" | tr '\n' ' ')"
}
saved() { sed 1d "${LIST_FIGURES_F}"; }

save_list_figures
check "nothing noted: nothing written" "$([ -f "${LIST_FIGURES_F}" ] && echo file)" ""

note_list_figures "1 2 3 4" "${T}/uniq" "1 2"
save_list_figures
check "size, entries and unique count per list; a block list without a line has 0, an allowlist none" "$(saved)" \
"hagezi:tif|19.09 MiB|1116351|969185
https://lists.invalid/a.txt|15.77 KiB|1043|0
/etc/adblock-lean/local-allowlist-01|0.00 B|0|"
check "first line: the time" "$(head -n1 "${LIST_FIGURES_F}" | sed 's/[0-9][0-9]*$/N/')" "at N"
check "the RAM file is gone after saving" "$([ -f "${ABL_TMP_DIR}/list-figures" ] && echo file)" ""

note_list_figures "1" "" ""
note_list_figures "1 2" "${T}/uniq" "1 2"
save_list_figures
check "a list noted twice (retry, two blocksets) appears once, the newest figures" "$(saved)" \
"hagezi:tif|19.09 MiB|1116351|969185
https://lists.invalid/a.txt|15.77 KiB|1043|0"
note_list_figures "1" "" ""
save_list_figures
check "deduplication off: no unique count" "$(saved)" "hagezi:tif|19.09 MiB|1116351|"

P="${B}/usr/lib/adblock-lean/abl-process.sh"
check "the generation notes the figures of every part, before the unique counts are removed" \
	"$(awk '/^\tnote_list_figures "\$\{block_indexes\} \$\{ipv4_block_indexes\} \$\{allow_indexes\}"/ { a = NR }
		/rm -f "\$\{proc_dir\}\/uniq_stats"/ { b = NR } END { print (a && b && a < b) }' "${P}")" "1"
check "saved only when new lists got installed" "$(grep -c 'then save_run_status 1; save_list_figures$' "${B}/adblock-lean")" "1"

if [ "${fails}" = 0 ]
then echo "PASS ${n}/${n}"
else echo "FAIL ${fails}/${n}"; exit 1
fi
