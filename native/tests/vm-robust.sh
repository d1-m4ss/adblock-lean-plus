#!/bin/sh
# Robustness checks of `abl-engine serve` inside the aarch64 OpenWrt VM (BusyBox ash). Needs in /tmp:
# abl-engine, dnstool, real.idx (a valid index that blocks adsterra.com). Exit code = number of failed checks.
# Every check is an assert; processes are killed by PID (no pgrep -f).
cd /tmp || exit 1
P=0; F=0
ok()   { P=$((P+1)); echo "PASS  $1"; }
bad()  { F=$((F+1)); echo "FAIL  $1 ($2)"; }
chk()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', want '$3'"; fi; }
lt()   { if [ "$2" -lt "$3" ]; then ok "$1 ($2 < $3)"; else bad "$1" "$2 >= $3"; fi; }
ask()  { /tmp/dnstool ask "$1" "$2" "${3:-3000}"; }          # prints "rcode=N ms=M" or "timeout ms=M"
rc()   { echo "$1" | sed 's/^rcode=\([0-9]*\).*/\1/; s/^timeout.*/T/'; }
ms()   { echo "$1" | sed 's/.*ms=//'; }
up_s() { awk '{printf "%d", $1*100}' /proc/uptime; }         # centiseconds
S=127.0.0.1:5359
PIDS=""
EXTRA=""
start_serve() { # port index upstreams...
	port=$1; idx=$2; shift 2; args=""
	for u in "$@"; do args="$args --upstream $u"; done
	/tmp/abl-engine serve --listen 127.0.0.1:$port --index $idx $args --cache 4096 $EXTRA --marker /tmp/rb-$port.opening >/tmp/serve-$port.log 2>&1 &
	LASTPID=$!; PIDS="$PIDS $LASTPID"
}
cleanup() { for p in $PIDS; do kill $p 2>/dev/null; done; }
trap cleanup EXIT
waitfor() { # target name wanted-rcode maxtries
	i=0; while [ $i -lt $4 ]; do r=$(ask "$1" "$2" 300); [ "$(rc "$r")" = "$3" ] && return 0; i=$((i+1)); sleep 1; done; return 1
}

cp /tmp/real.idx /tmp/rb.idx
/tmp/dnstool echo 127.0.0.1:5401 2>/tmp/echo.log & ECHO=$!; PIDS="$PIDS $ECHO"
# 5499: nothing listens there = a silent upstream, and it comes FIRST in the list
printf "1796400000 aa:bb:cc:dd:ee:01 127.0.0.1 testhost *\n" > /tmp/rb.leases
MAINX="--stats log --control /tmp/rb.sock --state /tmp/rb.state --leases /tmp/rb.leases"
EXTRA="$MAINX"
start_serve 5359 /tmp/rb.idx 127.0.0.1:5499 127.0.0.1:5401; SRV=$LASTPID
EXTRA=""
waitfor $S adsterra.com 3 10 && ok "serve answers" || bad "serve answers" "no NXDOMAIN for a blocked name"

echo "== basic"
chk "blocked name -> NXDOMAIN" "$(rc "$(ask $S adsterra.com)")" 3
chk "subdomain of a blocked name -> NXDOMAIN" "$(rc "$(ask $S x.y.adsterra.com)")" 3

echo "== dead upstream first, live second"
r=$(ask $S fail1.example.net); chk "first query is answered via the live upstream" "$(rc "$r")" 0; lt "first query within the attempt timeout + margin (ms)" "$(ms "$r")" 1500
r=$(ask $S fail2.example.net); chk "second query answered" "$(rc "$r")" 0; lt "second query goes straight to the live upstream (ms)" "$(ms "$r")" 200

echo "== a silent upstream must not stall other queries (only a dead upstream, 60 silent names in flight)"
start_serve 5360 /tmp/rb.idx 127.0.0.1:5499; S2=$LASTPID
waitfor 127.0.0.1:5360 adsterra.com 3 10 || bad "serve2 up" "no answer"
i=0; while [ $i -lt 60 ]; do /tmp/dnstool ask 127.0.0.1:5360 silent$i.example.net 4000 >/dev/null 2>&1 & i=$((i+1)); done
sleep 1
r=$(ask 127.0.0.1:5360 adsterra.com 1000); chk "blocked name still answered" "$(rc "$r")" 3; lt "... immediately (ms)" "$(ms "$r")" 100
sleep 5
r=$(ask 127.0.0.1:5360 late.example.net 7000); chk "no live upstream -> SERVFAIL, not silence" "$(rc "$r")" 2
kill $S2 2>/dev/null

echo "== fuzz"
/tmp/dnstool fuzz $S 50000 >/tmp/fuzz.out; cat /tmp/fuzz.out
kill -0 $SRV 2>/dev/null && ok "serve alive after 50000 malformed packets" || bad "serve alive after fuzz" "process died"
chk "still blocks after fuzz" "$(rc "$(ask $S adsterra.com)")" 3
chk "still forwards after fuzz" "$(rc "$(ask $S afterfuzz.example.net)")" 0

echo "== kill -9 and restart (without procd: process start to first answer)"
kill -9 $SRV; sleep 1
t0=$(up_s); EXTRA="$MAINX"; start_serve 5359 /tmp/rb.idx 127.0.0.1:5401; SRV=$LASTPID; EXTRA=""
waitfor $S adsterra.com 3 20 && ok "serve back" || bad "serve back" "no answer"
dt=$(( $(up_s) - t0 )); lt "restart to first answer (centiseconds, incl. the 1 s poll granularity)" "$dt" 250

echo "== all upstreams down, then back"
kill $ECHO; sleep 1
r=$(ask $S down1.example.net 6000); chk "SERVFAIL while no upstream answers" "$(rc "$r")" 2; lt "... at the 4 s total deadline, not earlier and not much later (ms)" "$(ms "$r")" 4800
/tmp/dnstool echo 127.0.0.1:5401 2>/tmp/echo.log & ECHO=$!; PIDS="$PIDS $ECHO"
waitfor $S back.example.net 0 15 && ok "upstream recovered" || bad "upstream recovered" "still no answer after 15 s"

echo "== statistics (control socket)"
/tmp/dnstool ask $S ecsprobe.adsterra.com 3000 ecs >/dev/null
sm=$(/tmp/abl-engine stats /tmp/rb.sock summary 2>&1); pg=$(/tmp/abl-engine stats /tmp/rb.sock page blocked 0 2>&1)
case "$sm" in *"top_blocked "*adsterra.com*) ok "summary lists the blocked name";; *) bad "summary" "$sm";; esac
case "$sm" in *"hour "*) ok "summary has hourly lines";; *) bad "summary hours" "$sm";; esac
case "$pg" in *"	b	adsterra.com"*) ok "page blocked shows the query";; *) bad "page" "$pg";; esac
case "$pg" in *"127.0.0.1	testhost	A	b	ecsprobe.adsterra.com"*) ok "client name from the leases file";; *) bad "client name" "$pg";; esac
case "$(/tmp/abl-engine stats /tmp/rb.sock page all x 2>&1)" in ERROR*) ok "bad page number refused";; *) bad "bad page" "";; esac

echo "== index handling"
head -c 5000 /tmp/real.idx > /tmp/rb.idx.new && mv /tmp/rb.idx.new /tmp/rb.idx; sleep 5
chk "truncated index rejected, old one kept" "$(rc "$(ask $S adsterra.com)")" 3
echo newblock.example | /tmp/abl-engine mkindex /tmp/rb.idx.new && mv /tmp/rb.idx.new /tmp/rb.idx; sleep 5
chk "a different valid index is applied: its new name is blocked" "$(rc "$(ask $S x.newblock.example)")" 3
chk "... and the name only the old index had is not blocked any more" "$(rc "$(ask $S adsterra.com)")" 0
cp /tmp/real.idx /tmp/rb.idx.new && mv /tmp/rb.idx.new /tmp/rb.idx; sleep 5
chk "the real index is back" "$(rc "$(ask $S adsterra.com)")" 3
echo garbage > /tmp/bad.idx; rm -f /tmp/bad.idx.prev
start_serve 5361 /tmp/bad.idx 127.0.0.1:5401; S3=$LASTPID; sleep 2
kill -0 $S3 2>/dev/null && ok "serve with a broken index does not exit" || bad "broken index at start" "process exited"
chk "empty index: names are forwarded, not SERVFAIL" "$(rc "$(ask 127.0.0.1:5361 anything.example.net)")" 0
chk "empty index: nothing is blocked" "$(rc "$(ask 127.0.0.1:5361 adsterra.com)")" 0
grep -q "EMPTY index" /tmp/serve-5361.log && ok "warning about the empty index in the log" || bad "warning" "no EMPTY index line"
cp /tmp/real.idx /tmp/bad.idx.new && mv /tmp/bad.idx.new /tmp/bad.idx
waitfor 127.0.0.1:5361 adsterra.com 3 10 && ok "empty-index serve picks up the first valid index" || bad "pickup of the first index" "no NXDOMAIN in 10 s"
kill $S3 2>/dev/null
echo garbage > /tmp/crash.idx; cp /tmp/real.idx /tmp/crash.idx.prev; echo "opening $(stat -c %Y-%s /tmp/crash.idx)" > /tmp/rb-5362.opening
start_serve 5362 /tmp/crash.idx 127.0.0.1:5401; S4=$LASTPID; sleep 2
chk "marker present: current index skipped, .prev used" "$(rc "$(ask 127.0.0.1:5362 adsterra.com)")" 3
kill $S4 2>/dev/null

echo "== three upstreams, two stop on the fly"
/tmp/dnstool echo 127.0.0.1:5402 2>/dev/null & E2=$!; /tmp/dnstool echo 127.0.0.1:5403 2>/dev/null & E3=$!; PIDS="$PIDS $E2 $E3"
start_serve 5363 /tmp/rb.idx 127.0.0.1:5401 127.0.0.1:5402 127.0.0.1:5403; S5=$LASTPID
waitfor 127.0.0.1:5363 adsterra.com 3 10 || bad "serve5 up" "no answer"
n=0; i=0; while [ $i -lt 30 ]; do [ "$(rc "$(ask 127.0.0.1:5363 three$i.example.net 3000)")" = 0 ] && n=$((n+1)); i=$((i+1)); done
chk "all three alive: 30 of 30 answered" "$n" 30
kill $ECHO; sleep 0.3 2>/dev/null || sleep 1
n=0; i=0; while [ $i -lt 30 ]; do [ "$(rc "$(ask 127.0.0.1:5363 two$i.example.net 3000)")" = 0 ] && n=$((n+1)); i=$((i+1)); done
chk "one stopped: 30 of 30 answered" "$n" 30
kill $E2; sleep 1
n=0; i=0; while [ $i -lt 30 ]; do [ "$(rc "$(ask 127.0.0.1:5363 one$i.example.net 3000)")" = 0 ] && n=$((n+1)); i=$((i+1)); done
chk "two stopped: 30 of 30 answered" "$n" 30
kill $S5 2>/dev/null
/tmp/dnstool echo 127.0.0.1:5401 2>/tmp/echo.log & ECHO=$!; PIDS="$PIDS $ECHO"

echo "== slow-loris on TCP: one byte every 8 s must be cut off within the 30 s deadline"
r=$(/tmp/dnstool trickle 127.0.0.1:5359 8000); echo "$r"
ms_=$(echo "$r" | sed 's/closed after \([0-9]*\) ms/\1/'); lt "trickle connection closed (ms)" "$ms_" 36000

echo "== SIGTERM: counters are dumped with a timestamp, the process exits"
rm -f /tmp/rb.state; kill $SRV; sleep 1
kill -0 $SRV 2>/dev/null && bad "SIGTERM exit" "still running" || ok "SIGTERM: the process exited"
case "$(head -n1 /tmp/rb.state 2>/dev/null)" in "# "[0-9]*) ok "state file written with a timestamp";; *) bad "state file" "$(head -c 60 /tmp/rb.state 2>&1)";; esac
test -n "$(sed -n 2p /tmp/rb.state)" && ok "state file has the hourly counters" || bad "state file hours" "empty"

echo "RESULT pass=$P fail=$F"
exit $F
