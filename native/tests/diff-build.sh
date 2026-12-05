#!/bin/sh
# Differential test of `abl-engine build` against gen_blockset() of abl-process.sh (allow/dedup/uniq/whitelist stages).
# usage: bash diff-build.sh <abl-process.sh> <abl-engine> <domains.txt>   (needs gawk, GNU sed, coreutils, bash)
PROC="${1:?}"; ENG="${2:?}"; DOMS="${3:?}"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
AWK_CMD=gawk SORT_CMD=sort SED_CMD=${SED_CMD:-sed}
proc_dir="${T}/proc"; merged_allow_f="${T}/merged_allow"; adg_keep_f="${T}/keep"; mkdir -p "${proc_dir}"
for f in dedup_count_uniq rm_allow_domains whitelist_filter; do
	${AWK_CMD} -v f="${f}" '$0 ~ "^\t" f "\\(\\)$" { on = 1 } on { print } on && /^\t}$/ { exit }' "${PROC}" > "${T}/${f}.sh"
	[ -s "${T}/${f}.sh" ] || { echo "can not extract ${f}"; exit 1; }
	. "${T}/${f}.sh"
done
# --- fixtures from the real blockset names (deterministic)
gawk 'BEGIN{srand(7)} {r=rand(); if(r<0.5)print > "'"${T}"'/p1"; if(r>0.3&&r<0.8)print > "'"${T}"'/p2"; if(r>0.7)print > "'"${T}"'/p3"; if(r<0.0002)print > "'"${T}"'/pick"}' "${DOMS}"
head -n 60 "${T}/pick" > "${T}/allow1"
# parents of listed names, wildcard entries, single labels, a TLD
gawk -F. 'NR<=40 && NF>2 {s=$2; for(i=3;i<=NF;i++) s=s "." $i; print s} NR>=61 && NR<=90 && NF>2 {s=$2; for(i=3;i<=NF;i++) s=s "." $i; print "*." s}' "${T}/pick" >> "${T}/allow1"
printf 'com\n*.com\nzz-no-such.example\n*foo.example.com\nAB.invalid\n' >> "${T}/allow1"
head -n 30 "${T}/pick" | gawk -F. 'NF>2 {s=$2; for(i=3;i<=NF;i++) s=s "." $i; print s}' > "${T}/adg_allow1"
tail -n 10 "${T}/pick" >> "${T}/adg_allow1"
head -n 5 "${T}/pick" > "${T}/imp1"; sed -n 2p "${T}/adg_allow1" >> "${T}/imp1"
# local blocklist: names with >= 3 labels (so that their parents are not TLD-only), one with a '*.' prefix and upper case
gawk -F. 'NF>=3 && ++k<=6 { print $0; s=$2; for(i=3;i<=NF;i++) s=s "." $i; print "*." toupper(s) }' "${T}/pick" | sed -n '3,6p' > "${T}/local_bl"
# AdGuard exceptions that the local blocklist must veto: its own names and parents
sed -n '1p;3p' "${T}/local_bl" | sed 's/^\*\.//' | tr 'A-Z' 'a-z' >> "${T}/adg_allow1"
printf 'a.test\nb.test\n' > "${T}/testdoms"
n=0 fails=0
chk() { n=$((n+1)); cmp -s "${2}" "${3}" && return 0; fails=$((fails+1)); echo "FAIL ${1}"; diff "${2}" "${3}" | head -5; }
for dedup in 1 0; do for wl in 0 1; do for al in 1 0; do
	label="dedup=${dedup} whitelist=${wl} allow=${al}"
	rm -rf "${proc_dir}"; mkdir -p "${proc_dir}"; : > "${merged_allow_f}"; : > "${adg_keep_f}"
	# ---- reference (copy of the gen_blockset glue)
	dedup_cmd_or_cat=cat; block_dedup_or_cat=cat; tag=
	[ "${dedup}" = 1 ] && { dedup_cmd_or_cat="sort -u -"; block_dedup_or_cat=dedup_count_uniq; tag=1; }
	use_allowlist=
	if [ "${al}" = 1 ]; then
		cat "${T}/allow1" | ${dedup_cmd_or_cat} >> "${merged_allow_f}"; use_allowlist=1
		if [ "${wl}" != 1 ]; then
			cat "${T}/imp1" >> "${adg_keep_f}"
			${AWK_CMD} 'FILENAME == ARGV[1] { d = tolower($1); sub(/^\*\./, "", d); n = split(d, a, "."); s = a[n]; for (i = n - 1; i >= 1; i--) { s = a[i] "." s; covered[s] }; next }
				!($0 in covered)' "${T}/local_bl" "${T}/adg_allow1" > "${T}/adg_allow1.tmp"
			cat "${T}/adg_allow1.tmp" >> "${merged_allow_f}"
		fi
	fi
	if [ "${wl}" = 1 ]; then use_allowlist=1; printf '%s\n' $(cat "${T}/testdoms") >> "${merged_allow_f}"; allow_filter_or_cat=whitelist_filter
	else allow_filter_or_cat=cat; [ "${use_allowlist}" = 1 ] && allow_filter_or_cat=rm_allow_domains; fi
	[ "${use_allowlist}" = 1 ] && ${dedup_cmd_or_cat} < "${merged_allow_f}" | tee >(wc -w > "${proc_dir}/allow_stats") > "${T}/ref.allow"
	[ -f "${T}/ref.allow" ] || : > "${T}/ref.allow"
	for i in 1 2 3; do if [ -n "${tag}" ]; then sed "/^\$/d;s/\$/ ${i}/" "${T}/p${i}"; else cat "${T}/p${i}"; fi; done |
		${block_dedup_or_cat} | ${allow_filter_or_cat} | tee >(wc -w > "${proc_dir}/block_stats") > "${T}/ref.block"
	sleep 1
	[ -f "${proc_dir}/allow_stats" ] || echo 0 > "${proc_dir}/allow_stats"
	"${ENG}" keys block < "${T}/ref.block" > "${T}/ref.k.block"
	# allow entries enter the index unless a block entry has the same key
	"${ENG}" keys allow < "${T}/ref.allow" > "${T}/ref.k.allow"
	# ---- native
	rm -rf "${T}/np"; mkdir "${T}/np"
	args="--out ${T}/np/idx --proc-dir ${T}/np"
	[ "${dedup}" = 1 ] && args="${args} --dedup"; [ "${wl}" = 1 ] && args="${args} --whitelist --test-domains 'a.test b.test'"
	args="${args} --local-blocklist ${T}/local_bl --block 1:${T}/p1:${T}/imp1 --block 2:${T}/p2:${T}/imp1 --block 3:${T}/p3:${T}/imp1"
	[ "${al}" = 1 ] && args="${args} --allow 1:${T}/allow1 --adg-allow ${T}/adg_allow1"
	eval "${ENG} build ${args}" > "${T}/np/out" || { echo "build failed: ${label}"; fails=$((fails+1)); continue; }
	"${ENG}" dump "${T}/np/idx" > "${T}/np/keys" 2>/dev/null
	# expected index = block keys + allow keys not equal to a block key (type bit stripped for the comparison)
	gawk 'FNR==NR { b[strtonum("0x" $1)]; next } { print }' /dev/null "${T}/ref.k.block" > /dev/null
	python3 - "${T}/ref.k.block" "${T}/ref.k.allow" "${T}/exp" <<'PY'
import sys
b=[int(x,16) for x in open(sys.argv[1]).read().split()]
a=[int(x,16) for x in open(sys.argv[2]).read().split()]
bs=set(b)
exp=sorted(set(b)|{x for x in a if (x&~1) not in {y&~1 for y in bs}})
open(sys.argv[3],'w').write(''.join('%016x\n'%x for x in exp))
PY
	echo "  [${label}] block=$(cat ${proc_dir}/block_stats) allow=$(cat ${proc_dir}/allow_stats) refblock=$(wc -l <${T}/ref.k.block) idx=$(wc -l <${T}/np/keys)"
	chk "${label}: index keys" "${T}/exp" "${T}/np/keys"
	cmp_stat() { echo $(cat "${1}" 2>/dev/null) > "${T}/a.s"; echo $(cat "${2}" 2>/dev/null) > "${T}/b.s"; chk "${label}: ${3}" "${T}/a.s" "${T}/b.s"; }
	cmp_stat "${proc_dir}/block_stats" "${T}/np/block_stats" block_stats
	cmp_stat "${proc_dir}/allow_stats" "${T}/np/allow_stats" allow_stats
	if [ "${dedup}" = 1 ]; then
		sort "${proc_dir}/uniq_stats" > "${T}/a.u" 2>/dev/null || : > "${T}/a.u"; sort "${T}/np/uniq_stats" > "${T}/b.u" 2>/dev/null || : > "${T}/b.u"
		chk "${label}: uniq_stats" "${T}/a.u" "${T}/b.u"
	fi
	rm -f "${T}/ref.allow"
done; done; done
[ "${fails}" = 0 ] && echo "PASS ${n}/${n}" || { echo "FAIL ${fails}/${n}"; exit 1; }
