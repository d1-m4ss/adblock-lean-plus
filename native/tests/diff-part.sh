#!/bin/sh
# Differential test of `abl-engine part` against the shell reference (abl-process.sh, process_set_part pipeline).
# usage (inside a container/host with gawk, GNU sed, coreutils sort): sh diff-part.sh <abl-process.sh> <abl-engine> <fixtures-dir>...
# Compares, per input file and format: converted output, stats (words bytes), first rogue element, AdGuard allow/important
# files and the number of skipped rules.
PROC="${1:?abl-process.sh}"; ENG="${2:?abl-engine}"; shift 2
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
SED_CMD=${SED_CMD:-sed} AWK_CMD=gawk SORT_CMD=sort ABL_TMP_DIR="${T}" index=t
adg_allow_file="${T}/r.allow" adg_imp_file="${T}/r.imp" adg_skip_file="${T}/r.skip"
UTF8_BOM="$(printf '\357\273\277')"
for f in sanitize_part conv_hosts_to_raw conv_adguard_to_raw
do
	${AWK_CMD} -v f="${f}" '$0 ~ "^\t" f "\\(\\)$" { on = 1 } on { print } on && /^\t}$/ { exit }' "${PROC}" > "${T}/${f}.sh"
	[ -s "${T}/${f}.sh" ] || { echo "can not extract ${f}"; exit 1; }
	. "${T}/${f}.sh"
done
VAL_RE='^[[:alnum:]-]+$|^(\*|[[:alnum:]_-]+)([.][[:alnum:]_-]+)+$'
IPV4_RE='^((25[0-5]|(2[0-4]|1[0-9]|[1-9]|)[0-9])\.){3}(25[0-5]|(2[0-4]|1[0-9]|[1-9]|)[0-9])$'
n=0 fails=0
ref() { # 1: file, 2: format, 3: ipv4 (0|1)
	rm -f "${T}/r."* "${T}/ref."*
	local conv=cat re="${VAL_RE}" cc="tr A-Z a-z"
	case "${2}" in hosts) conv=conv_hosts_to_raw ;; adguard) conv=conv_adguard_to_raw ;; esac
	[ "${3}" = 1 ] && { re="${IPV4_RE}"; cc=cat; }
	# same stages as the pipeline in process_set_part; the two `tee >(...)` taps are run on saved copies of the stream
	# (identical input, no timing races)
	cat "${1}" | sanitize_part | ${conv} > "${T}/ref.conv"
	wc -wc < "${T}/ref.conv" > "${T}/ref.stats"
	${cc} < "${T}/ref.conv" > "${T}/ref.out"
	${SED_CMD} -nE "/${re}/d;p;:1 n;b1" < "${T}/ref.out" > "${T}/ref.rogue"
}
new() {
	rm -f "${T}/n."* "${T}/new.rogue"
	local ip=; [ "${3}" = 1 ] && ip=--ipv4
	"${ENG}" part --format "${2}" ${ip} --stats "${T}/new.stats" --rogue "${T}/new.rogue" \
		--allow "${T}/n.allow" --imp "${T}/n.imp" --skip "${T}/n.skip" < "${1}" > "${T}/new.out"
}
cmp_one() { # 1: label, 2: ref file, 3: new file
	n=$((n+1))
	[ -f "${2}" ] || : > "${2}"; [ -f "${3}" ] || : > "${3}"
	cmp -s "${2}" "${3}" && return 0
	fails=$((fails+1)); echo "FAIL ${1}"; diff "${2}" "${3}" | head -6
}
for dir in "$@"; do for f in "${dir}"/*; do
	[ -f "${f}" ] || continue
	for fmt in raw hosts adguard; do for ip in 0 1; do
		[ "${ip}" = 1 ] && [ "${fmt}" != raw ] && continue
		ref "${f}" "${fmt}" "${ip}"; new "${f}" "${fmt}" "${ip}"
		b="${f##*/} ${fmt} ipv4=${ip}"
		cmp_one "${b}: output" "${T}/ref.out" "${T}/new.out"
		# wc -wc pads its numbers: compare as 'words bytes'
		echo $(cat "${T}/ref.stats") > "${T}/ref.stats2"; echo $(cat "${T}/new.stats") > "${T}/new.stats2"
		cmp_one "${b}: stats" "${T}/ref.stats2" "${T}/new.stats2"
		cmp_one "${b}: first rogue element" "${T}/ref.rogue" "${T}/new.rogue"
		if [ "${fmt}" = adguard ]; then
			cmp_one "${b}: allow file" "${T}/r.allow" "${T}/n.allow"
			sort -u "${T}/r.imp" 2>/dev/null > "${T}/r.imp.s"; sort -u "${T}/n.imp" 2>/dev/null > "${T}/n.imp.s"
			cmp_one "${b}: important file (as a set)" "${T}/r.imp.s" "${T}/n.imp.s"
			cmp_one "${b}: skipped count" "${T}/r.skip" "${T}/n.skip"
		fi
	done; done
done; done
[ "${fails}" = 0 ] && echo "PASS ${n}/${n}" || { echo "FAIL ${fails}/${n}"; exit 1; }
