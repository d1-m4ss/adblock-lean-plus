#!/bin/sh
# Tests the statistics (abl-stats.sh, abl-stats-parse.awk) with BusyBox awk: the parser on hand-made dnsmasq log
# lines, one collector round (rotation, segments, counts-only, safety stop), the query log pages, the summary, and
# switching on/off. dnsmasq, procd, the service and the DNS check are stubs; everything is in a temporary directory.
# usage: sh tests/test-stats.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

B="$(cd "$(dirname "$0")/.." && pwd)"
S="${B}/usr/lib/adblock-lean/abl-stats.sh"
AWKF="${B}/usr/lib/adblock-lean/abl-stats-parse.awk"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T:?}"' EXIT

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "$(printf %s "${3}" | tr '\n' '|')" "$(printf %s "${2}" | tr '\n' '|')"
}
has() { case "${2}" in *"${3}"*) check "${1}" yes yes ;; *) check "${1}" "${2}" "...${3}..." ;; esac; }

## the parser
P="${T}/p"; mkdir -p "${P}"
now=$(date +%s); hms=$(date +%H:%M:%S); later=$(date -d @$((now + 1)) +%H:%M:%S); much=$(date -d @$((now + 9)) +%H:%M:%S)
cat > "${P}/log" <<L
Dec  4 $hms dnsmasq[1]: 1 10.0.0.5/1000 query[A] ads.example.com from 10.0.0.5
Dec  4 $hms dnsmasq[1]: 1 10.0.0.5/1000 config ads.example.com is NXDOMAIN
Dec  4 $hms dnsmasq[1]: 2 10.0.0.5/1001 query[A] printer from 10.0.0.5
Dec  4 $hms dnsmasq[1]: 2 10.0.0.5/1001 config printer is NXDOMAIN
Dec  4 $hms dnsmasq[1]: 3 10.0.0.5/1002 query[PTR] 9.0.0.10.in-addr.arpa from 10.0.0.5
Dec  4 $hms dnsmasq[1]: 3 10.0.0.5/1002 config 9.0.0.10.in-addr.arpa is NXDOMAIN
Dec  4 $hms dnsmasq[1]: 4 10.0.0.5/1003 query[A] nas.lan from 10.0.0.5
Dec  4 $hms dnsmasq[1]: 4 10.0.0.5/1003 DHCP nas.lan is 10.0.0.20
Dec  4 $hms dnsmasq[1]: 5 10.0.0.5/1004 query[A] tv.lan from 10.0.0.5
Dec  4 $hms dnsmasq[1]: 5 10.0.0.5/1004 config tv.lan is NXDOMAIN
Dec  4 $hms dnsmasq[1]: 6 10.0.0.6/1005 query[AAAA] openwrt.org from 10.0.0.6
Dec  4 $hms dnsmasq[1]: 6 10.0.0.6/1005 cached openwrt.org is 2a03::1
Dec  4 $hms dnsmasq[1]: Host                           Address                                  Flags      Expires                  Source
Dec  4 $hms dnsmasq[1]: ------------------------------ ---------------------------------------- ---------- ------------------------ ------------
Dec  4 $hms dnsmasq[1]: a.example.                     1.2.3.4                                  4F         Fri Dec  4 01:37:32 2026
Dec  4 $later dnsmasq[1]: b.example.                     1.2.3.5                                  4F         Fri Dec  4 01:37:32 2026
Dec  4 $later dnsmasq[1]: 7 10.0.0.6/1006 query[A] x.example from 10.0.0.6
Dec  4 $later dnsmasq[1]: 7 10.0.0.6/1006 forwarded x.example to 127.0.0.1#5053
Dec  4 $later dnsmasq[1]: server 127.0.0.1#5053: queries sent 120, retried 0, failed 2, nxdomain replies 3, avg. latency 21ms
Dec  4 $later dnsmasq[1]: possible DNS-rebind attack detected: y.example
Dec  4 $later dnsmasq[1]: overflow: 12 log entries lost
Dec  4 $much dnsmasq[1]: Host                           Address                                  Flags      Expires                  Source
Dec  4 $much dnsmasq[1]: c.example.                     1.2.3.6                                  4F         Fri Dec  4 01:37:32 2026
Dec  4 $(date -d @$((now + 20)) +%H:%M:%S) dnsmasq-dhcp[1]: DHCPACK(br-lan) 10.0.0.30 aa:bb:cc:dd:ee:ff phone
L
parse() { busybox awk -v D="${P}" -v LOGGER="cat >> ${P}/syslog" "$@" -f "${AWKF}" "${F:-${P}/log}" 2>/dev/null; }
parse
check "parser: results" "$(cut -f4,5 "${P}/r.cur" | tr '\t\n' ': ')" "b:ads.example.com l:printer l:9.0.0.10.in-addr.arpa l:nas.lan l:tv.lan c:openwrt.org f:x.example "
e=$(head -n1 "${P}/r.cur" | cut -f1); d=$((now - e)); [ "${d}" -lt 0 ] && d=$((0 - d))
check "parser: epoch from local time" "$([ "${d}" -le 2 ] && echo ok || echo "off by ${d} s")" ok
check "parser: client and type" "$(head -n1 "${P}/r.cur" | cut -f2,3)" "10.0.0.5	A"
check "parser: lost entries counted" "$(cat "${P}/lost" 2>/dev/null)" 12
check "parser: one hour line (total blocked cached forwarded)" "$(cut -d' ' -f2- "${P}/hour")" "7 1 1 1"
check "parser: upstream answer time" "$(cut -d' ' -f2- "${P}/upstream")" "127.0.0.1#5053 21 120 2"
check "parser: lines passed to syslog" "$(sed 's/^.*dnsmasq[^ ]* //' "${P}/syslog" | cut -c1-20 | tr '\n' '|')" "possible DNS-rebind |overflow: 12 log ent|DHCPACK(br-lan) 10.0|"
check "parser: this hour's names kept for the next chunk" "$(grep -c '^b	ads.example.com	1$' "${P}/htop") $(grep -c '^d	10.0.0.5	5$' "${P}/htop")" "1 1"
prev=$(( (now / 3600 - 1) * 3600 ))
printf '%s 9 5 2 2\n' "${prev}" > "${P}/hour"; printf 'b\tads.x\t5\nb\tads.y\t2\nd\t10.0.0.9\t7\n' > "${P}/htop"
printf 'Dec  4 %s dnsmasq[1]: 9 10.0.0.7/1 query[A] t.example from 10.0.0.7\nDec  4 %s dnsmasq[1]: 9 10.0.0.7/1 config t.example is NXDOMAIN\n' "${hms}" "${hms}" > "${P}/log2"
F="${P}/log2" parse
check "parser: new hour: last hour's line" "$(cat "${P}/hours")" "${prev} 9 5 2 2"
check "parser: new hour: last hour's top lists" "$(tr '\n' '|' < "${P}/tops")" "${prev} b 5 ads.x|${prev} b 2 ads.y|${prev} d 7 10.0.0.9|"
check "parser: new hour: names start again" "$(cut -f2,3 "${P}/htop" | tr '\t\n' ':|')" "t.example:1|10.0.0.7:1|"
busybox awk 'BEGIN { for (i = 0; i < 20500; i++) printf "b\tn%d.example\t1\n", i; print "b\tbusy.example\t360" }' > "${P}/htop"
printf '%s 1 1 0 0\n' $(( now / 3600 * 3600 )) > "${P}/hour"
F=/dev/null parse
check "parser: >20000 names: 10000 kept, the busy one among them" "$(grep -c '^b' "${P}/htop") $(grep -c '^b	busy.example	360$' "${P}/htop")" "10000 1"
rm -f "${P}/r.cur"; F="${P}/log2" parse -v NOREC=1
check "parser: counts only: no records" "$([ -e "${P}/r.cur" ] && echo records || echo none)" none

## stubs for the script
mkdir -p "${T}/cfg" "${T}/confd" "${T}/run"
cat > "${T}/sig" <<-EOF
	#!/bin/sh
	echo "\$1" >> "${T}/sig.calls"
	# dnsmasq opens a new log on SIGUSR2, unless told not to
	[ "\$1" != 12 ] || [ -f "${T}/noreopen" ] || : > "${T}/run/abl-q.log"
EOF
printf '#!/bin/sh\necho restart >> "%s/restart.calls"\n' "${T}" > "${T}/restart"
printf '#!/bin/sh\necho "$*" >> "%s/svc.calls"\n' "${T}" > "${T}/svc"
printf '#!/bin/sh\n[ ! -f "%s/dnsfail" ]\n' "${T}" > "${T}/dns"
printf '#!/bin/sh\ncat >/dev/null; echo "$*" >> "%s/logger.calls"\n' "${T}" > "${T}/logger"
printf '#!/bin/sh\ncat "%s/uci.out" 2>/dev/null\n' "${T}" > "${T}/uci"
mkdir -p "${T}/varetc"
chmod 755 "${T}/sig" "${T}/restart" "${T}/svc" "${T}/dns" "${T}/logger" "${T}/uci"
printf '1796400000 aa:bb:cc:dd:ee:01 10.0.0.5 laptop *\n1796400000 aa:bb:cc:dd:ee:02 10.0.0.6 * *\n' > "${T}/leases"
export ABL_CFG_DIR="${T}/cfg" STATS_DIR="${T}/d" STATS_RUN_DIR="${T}/run" STATS_LIB="${B}/usr/lib/adblock-lean" \
	STATS_CONF_DIRS="${T}/confd" STATS_SVC="${T}/svc" STATS_LEASES="${T}/leases" STATS_LOCK="${T}/lock" \
	STATS_SIGNAL="${T}/sig" STATS_RESTART="${T}/restart" STATS_RUNNING=false STATS_DNS_CHECK="${T}/dns" \
	STATS_LOGGER="${T}/logger" STATS_NOWAIT=1 STATS_SEGS=12 STATS_DNSMASQ_FILES="${T}/confd/* ${T}/varetc/*" STATS_UCI="${T}/uci"
st() { sh "${S}" "$@" 2>&1; }
calls() { [ -f "${T}/$1.calls" ] && tr '\n' ' ' < "${T}/$1.calls"; rm -f "${T}/$1.calls"; }
C="${T}/confd/adblock-lean-plus-stats.conf"

## switching on and off
out=$(st on log)
check "on log: says so" "${out}" "statistics on (log)"
check "on log: mode file" "$(cat "${T}/cfg/stats")" "mode=log"
check "on log: dnsmasq conf" "$(cat "${C}")" "log-queries=extra
log-facility=${T}/run/abl-q.log
log-async=50"
check "on log: dnsmasq restarted once" "$(calls restart)" "restart "
check "on log: service enabled and started" "$(calls svc)" "enable start "
out=$(st on counts)
check "on counts (already loaded): no dnsmasq restart" "$(calls restart)" ""
check "on counts: mode file" "$(cat "${T}/cfg/stats")" "mode=counts"
calls svc >/dev/null
check "status" "$(st status | grep -E '^(mode|loaded|stopped)=' | tr '\n' ' ')" "mode=counts loaded=1 stopped= "
out=$(st on bogus)
has "on: bad mode refused" "${out}" "mode must be counts or log"
echo 4242 > "${T}/lock"; sleep 300 & sl=$!; echo "${sl}" > "${T}/lock"
has "on: a running switch is respected" "$(st on log)" "already running"
kill "${sl}" 2>/dev/null; rm -f "${T}/lock"
out=$(st off)
check "off: says so" "$(echo "${out}" | tail -n1)" "statistics off"
check "off: service stopped and disabled" "$(calls svc)" "stop disable "
check "off: conf removed, dnsmasq restarted" "$([ -e "${C}" ] && echo left || echo gone) $(calls restart)" "gone restart "
check "off: mode file and data removed" "$([ -e "${T}/cfg/stats" ] || [ -e "${T}/d" ] && echo left || echo gone)" gone
: > "${T}/dnsfail"
out=$(st on log)
has "on, DNS fails: refused" "${out}" "dnsmasq did not answer"
check "on, DNS fails: put back (no conf, no mode, restarted twice)" "$([ -e "${C}" ] || [ -e "${T}/cfg/stats" ] && echo left || echo clean) $(calls restart)" "clean restart restart "
check "on, DNS fails: service not started" "$(calls svc)" ""
rm -f "${T}/dnsfail"
echo mode=log > "${T}/cfg/stats"
st boot >/dev/null
check "boot before dnsmasq: conf written, no restart" "$(cat "${C}" | head -n1) $(calls restart)" "log-queries=extra "
rm -f "${C}"; STATS_RUNNING=true st boot >/dev/null
check "boot with dnsmasq running: restart" "$(calls restart)" "restart "
STATS_RUNNING=true st unload >/dev/null
check "unload: conf removed, restart" "$([ -e "${C}" ] && echo left || echo gone) $(calls restart)" "gone restart "

## one collector round
st boot >/dev/null; calls restart >/dev/null
mkdir -p "${T}/d"; cp "${P}/log" "${T}/run/abl-q.log"; rm -f "${T}/d/tops" "${T}/d/hours" "${T}/d/upstream.hist" "${T}/d/collect.log"
check "round: no stderr while the hourly files do not exist yet" "$(sh "${S}" once 2>&1 >/dev/null)" ""
check "round: log rotated, new one opened, old one removed" "$([ -e "${T}/run/abl-q.log" ] && echo new) $([ -e "${T}/run/abl-q.1" ] && echo old-left || echo old-gone)" "new old-gone"
check "round: records written" "$(wc -l < "${T}/d/r.cur")" 7
check "round: SIGUSR2 (the log brought its own answer times: no SIGUSR1)" "$(calls sig)" "12 "
cp "${P}/log" "${T}/run/abl-q.log"; : > "${T}/noreopen"
st once >/dev/null
check "round: dnsmasq does not reopen: old log emptied, said so" "$(wc -c < "${T}/run/abl-q.1") $(grep -c 'did not reopen' "${T}/d/collect.log")" "0 1"
rm -f "${T}/noreopen"; calls sig >/dev/null
rm -f "${T}/d/upstream"; st once >/dev/null
check "round: no answer times for an hour: SIGUSR1" "$(calls sig)" "10 "
# segments: 2 at most here (STATS_SEGS=2: one segment and r.cur)
cp "${P}/log" "${T}/run/abl-q.log"; STATS_SEG=100 STATS_SEGS=2 st once >/dev/null
cp "${P}/log" "${T}/run/abl-q.log"; STATS_SEG=100 STATS_SEGS=2 st once >/dev/null
check "round: full r.cur becomes a segment, the oldest is dropped" "$(ls "${T}/d/seg" | tr '\n' ' ')$([ -e "${T}/d/r.cur" ] && echo cur)" "0000000002 "
# a switch to counts removes seg/ and r.cur while a round runs: a stand-in ls removes them just before listing
mkdir -p "${T}/race" "${T}/d/seg"; : > "${T}/d/seg/0000000001"; : > "${T}/d/seg/0000000002"; : > "${T}/d/seg/0000000003"
printf '%s\n' '#!/bin/sh' 'case "$1" in */seg) rm -rf "$1" "${1%/seg}/r.cur";; esac' 'exec busybox ls "$@"' > "${T}/race/ls"; chmod +x "${T}/race/ls"
head -c 200 "${P}/log" > "${T}/d/r.cur"
check "round: no stderr when seg/ goes away during the round" "$(PATH="${T}/race:${PATH}" STATS_SEG=100 STATS_SEGS=2 sh "${S}" once 2>&1 >/dev/null)" ""
rm -rf "${T}/race"; mkdir -p "${T}/d/seg"; : > "${T}/d/seg/0000000009"; : > "${T}/d/r.cur" # records for the counts check below
echo mode=counts > "${T}/cfg/stats"
cp "${P}/log" "${T}/run/abl-q.log"; st once >/dev/null
check "round, counts only: no records kept" "$(ls "${T}/d" | grep -cE '^(r.cur|seg)$')" 0
echo mode=log > "${T}/cfg/stats"
printf '%0600d' 0 > "${T}/run/abl-q.log"; calls restart >/dev/null
STATS_MAXLOG=500 st once >/dev/null
check "round: log too big: logging off, restart, STOPPED" "$([ -e "${C}" ] && echo conf-left || echo conf-gone) $(calls restart)$(cut -d' ' -f2- "${T}/d/STOPPED" | cut -c1-28)" "conf-gone restart the query log grew over 0 MB"
check "round: log too big: syslog warning" "$(calls logger)" "-p user.warn statistics stopped: the query log grew over 0 MB: dnsmasq did not open a new file "
check "status shows the stop" "$(st status | grep '^stopped=' | cut -c1-30)" "stopped=the query log grew ove"
rm -rf "${T}/d"; st boot >/dev/null

## another log setting for dnsmasq; the collector while not collecting
rm -rf "${T}/d"; echo mode=log > "${T}/cfg/stats"; st boot >/dev/null; calls restart >/dev/null; calls logger >/dev/null
echo "dhcp.cfg01411c.logfacility='/tmp/dns.log'" > "${T}/uci.out"
has "on: refused with uci logfacility" "$(st on log)" "already has a log setting (uci dhcp logfacility)"
rm -f "${T}/uci.out"; printf 'log-async=20\n' > "${T}/varetc/dnsmasq.conf.cfg01411c"
has "on: refused with log-async in the generated config" "$(st on log)" "already has a log setting (${T}/varetc/dnsmasq.conf.cfg01411c)"
rm -f "${C}"; st boot >/dev/null
check "boot with another log setting: no conf, STOPPED, warning" "$([ -e "${C}" ] && echo conf || echo no-conf) $(cut -d' ' -f2- "${T}/d/STOPPED" | cut -c1-31) $(calls logger | cut -c1-48)" "no-conf dnsmasq has another log setting -p user.warn statistics not started: dnsmasq has"
rm -f "${T}/varetc/dnsmasq.conf.cfg01411c"; rm -rf "${T}/d"; calls restart >/dev/null
# the conf file disappeared (or the conf-dir changed): put back, dnsmasq restarted
st boot >/dev/null; rm -f "${C}"
STATS_RUNNING=true st idle >/dev/null
check "not collecting, conf gone: put back, restart" "$(head -n1 "${C}") $(calls restart)" "log-queries=extra restart "
# a conflict found while not collecting: safety stop
printf 'log-facility=/x\n' > "${T}/confd/other.conf"; rm -f "${C}"
st idle >/dev/null
check "not collecting, another log setting: STOPPED" "$(cut -d' ' -f2- "${T}/d/STOPPED")" "dnsmasq has another log setting (${T}/confd/other.conf)"
rm -f "${T}/confd/other.conf"; calls restart >/dev/null; calls logger >/dev/null
# stopped, but a conf file and a log are still there: both removed, dnsmasq restarted
conf_text() { printf 'log-queries=extra\nlog-facility=%s\nlog-async=50\n' "${T}/run/abl-q.log"; }
conf_text > "${C}"; echo x > "${T}/run/abl-q.log"
st idle >/dev/null
check "stopped with a stray conf and log: removed, restart" "$([ -e "${C}" ] && echo conf)$([ -e "${T}/run/abl-q.log" ] && echo log) $(calls restart)" " restart "
rm -rf "${T}/d"

## the query log
mkdir -p "${T}/d/seg"
# 120 records: seg 1 = 1..50, seg 2 = 51..100, r.cur = 101..120; every third is blocked
busybox awk -v D="${T}/d" 'BEGIN { for (i = 1; i <= 120; i++) {
	f = i <= 50 ? D "/seg/0000000001" : i <= 100 ? D "/seg/0000000002" : D "/r.cur"
	printf "%d\t10.0.0.%d\tA\t%s\tn%d.example\n", 1796400000 + i, (i % 2 ? 5 : 6), (i % 3 ? "f" : "b"), i > f } }'
pg() { st page "$@"; }
check "page 0: 50 rows, newest first, last line more 1" "$(pg all 0 | wc -l) $(pg all 0 | head -n1 | cut -f6) $(pg all 0 | sed -n 50p | cut -f6) $(pg all 0 | tail -n1)" "52 n120.example n71.example more 1"
check "page: what the whole log covers (oldest record, records kept)" "$(pg all 0 | grep '^span')" "span 1796400001 120"
check "page 0: client name from DHCP leases" "$(pg all 0 | head -n2 | cut -f2,3 | tr '\t\n' ': ')" "10.0.0.6:- 10.0.0.5:laptop "
check "page 2: the last 20, more 0" "$(pg all 2 | head -n1 | cut -f6) $(pg all 2 | sed -n 20p | cut -f6) $(pg all 2 | tail -n1)" "n20.example n1.example more 0"
check "page 1 ends exactly at the oldest: more 0" "$(pg blocked 0 | grep -c example) $(pg blocked 0 | tail -n1)" "40 more 0"
check "blocked only" "$(pg blocked 0 | head -n3 | cut -f5,6 | tr '\t\n' ': ')" "b:n120.example b:n117.example b:n114.example "
check "allowed only" "$(pg allowed 0 | head -n2 | cut -f6 | tr '\n' ' ')" "n119.example n118.example "
check "search by name" "$(pg all 0 n11 | grep -c example)" 11
check "search by name, any case" "$(pg all 0 N119 | grep -c example)" 1
check "search by client name" "$(pg all 0 LAPTOP | head -n1 | cut -f6) $(pg all 0 laptop | grep -c example)" "n119.example 50"
has "search: odd characters refused" "$(pg all 0 'a"b')" "search: letters"
has "page: not a number refused" "$(pg all x)" "page: a number"
rm -rf "${T}/d"; mkdir -p "${T}/d"
check "no records: more 0" "$(pg all 0)" "more 0"

## the summary
now=$(date +%s); h=$(( now / 3600 * 3600 ))
printf '%s 100 30 50 20\n%s 10 1 5 4\n' $((h - 30 * 3600)) $((h - 3600)) > "${T}/d/hours"
printf '%s 20 5 10 5\n' "${h}" > "${T}/d/hour"
printf '%s b 9 ads.a\n%s b 4 ads.b\n%s d 8 10.0.0.5\n%s b 99 old.ads\n' $((h - 3600)) $((h - 3600)) $((h - 3600)) $((h - 30 * 3600)) > "${T}/d/tops"
printf 'b\tads.b\t7\nd\t10.0.0.6\t3\n' > "${T}/d/htop"
printf '%s 127.0.0.1#5053 20 10 0\n%s 127.0.0.1#5054 30 10 0\n%s 127.0.0.1#5055 99 0 0\n' "${now}" "${now}" "${now}" > "${T}/d/upstream.hist"
printf '%s 127.0.0.1#5053 20 10 0\n' "${now}" > "${T}/d/upstream"
out=$(st summary)
check "summary: hours of the last 24 h, current hour too" "$(echo "${out}" | grep '^hour' | tr '\n' '|')" "hour $((h - 3600)) 10 1 5 4|hour ${h} 20 5 10 5|"
check "summary: top blocked, merged, old hours left out" "$(echo "${out}" | grep '^top_blocked' | tr '\n' '|')" "top_blocked 11 ads.b|top_blocked 9 ads.a|"
check "summary: top clients with names" "$(echo "${out}" | grep '^top_client' | tr '\n' '|')" "top_client 8 10.0.0.5 laptop|top_client 3 10.0.0.6 -|"
check "summary: upstream now" "$(echo "${out}" | grep '^upstream ')" "upstream 127.0.0.1#5053 20 10 0"
check "summary: upstream age" "$(echo "${out}" | sed -n 's/^upstream_age //p' | busybox awk '{ print ($1 >= 0 && $1 <= 2) ? "ok" : $1 }')" ok
check "summary: hourly answer time (servers that were asked)" "$(echo "${out}" | grep '^upstream_hour')" "upstream_hour ${h} 25"
mv "${T}/d/tops" "${T}/d/tops.x"
check "summary: no finished hour yet (no tops file): this hour's top" "$(st summary | grep '^top_blocked' | tr '\n' '|')" "top_blocked 7 ads.b|"
mv "${T}/d/tops.x" "${T}/d/tops"
check "summary: asks the collector for answer times" "$([ -e "${T}/d/want-lat" ] && echo yes)" yes

## the LuCI backend (rpcd): the same data as JSON
R="${T}/rpcd"
sed "s|^STATS_SCRIPT=.*|STATS_SCRIPT=${S}|; s|^ABL_CFG_DIR=.*|ABL_CFG_DIR=${T}/cfg|; s|^STATS_LOCK=.*|STATS_LOCK=${T}/lock|; s|^STATS_LOG=.*|STATS_LOG=${T}/switch.log|" \
	"${B}/../luci-app/luci-app-adblock-lean/root/usr/libexec/rpcd/luci.adblock-lean" > "${R}"
j=$(sh "${R}" call get_stats </dev/null 2>&1)
jf() { echo "${j}" | jsonfilter -e "$1" 2>/dev/null; }
check "rpcd get_stats: mode and hours" "$(jf '@.mode') $(jf '@.hours[1][0]') $(jf '@.hours[1][2]')" "log ${h} 5"
check "rpcd get_stats: top lists" "$(jf '@.top_blocked[0][0]') $(jf '@.top_blocked[0][1]') $(jf '@.top_clients[0][1]') $(jf '@.top_clients[1][1]')" "ads.b 11 laptop "
check "rpcd get_stats: answer times" "$(jf '@.upstream[0][1]') $(jf '@.upstream_hours[0][1]')" "20 25"
# the pages show times in the router's zone: the offset from UTC in seconds (POSIX TZ: UTC-2 is two hours east)
j=$(TZ=UTC-2 sh "${R}" call get_stats </dev/null 2>&1); check "rpcd get_stats: tz_offset east" "$(jf '@.tz_offset')" "7200"
j=$(TZ='<-0330>3:30' sh "${R}" call get_stats </dev/null 2>&1); check "rpcd get_stats: tz_offset west, half hour" "$(jf '@.tz_offset')" "-12600"
j=$(TZ=UTC sh "${R}" call get_stats </dev/null 2>&1); check "rpcd get_stats: tz_offset UTC" "$(jf '@.tz_offset')" "0"
printf '1796400001\t10.0.0.6\tA\tb\tads.example\n1796400002\t10.0.0.5\tAAAA\tf\tok.example\n' > "${T}/d/r.cur"
j=$(echo '{"filter":"all","page":0,"search":""}' | sh "${R}" call get_querylog 2>&1)
check "rpcd get_querylog: rows newest first, empty client name" "$(jf '@.ok') $(jf '@.more') $(jf '@.rows[0][5]') $(jf '@.rows[0][2]'):$(jf '@.rows[1][2]'):$(jf '@.rows[1][4]')" "true false ok.example laptop::b"
check "rpcd get_querylog: what the log covers" "$(jf '@.log_from') $(jf '@.log_count')" "1796400001 2"
# a time window: the router's clock is far past these records, so the last 15 minutes hold none of them
j=$(echo '{"filter":"all","page":0,"search":"","window":900}' | sh "${R}" call get_querylog 2>&1)
check "rpcd get_querylog: window of 15 min, older records left out" "$(jf '@.ok') $(jf '@.rows[0][5]') $(jf '@.log_count')" "true  2"
check "page since: only records from then on" "$(st page all 0 '' 1796400002 | cut -f6 | tr '\n' ' ')" "ok.example span 1796400001 2 more 0 "
check "page since: not a number refused" "$(st page all 0 '' 12x)" "ERROR: since: a number"
j=$(echo '{"filter":"all","page":0,"search":"a;b"}' | sh "${R}" call get_querylog 2>&1)
check "rpcd get_querylog: bad search refused" "$(jf '@.ok')" "false"
j=$(echo '{"mode":"loud"}' | sh "${R}" call set_stats 2>&1)
check "rpcd set_stats: bad mode refused" "$(jf '@.ok')" "false"

if [ "${fails}" = 0 ]; then echo "PASS ${n}/${n}"; else echo "FAIL ${fails}/${n}"; exit 1; fi
