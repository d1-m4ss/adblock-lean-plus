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
start_serve() { # port index upstreams...
	port=$1; idx=$2; shift 2; args=""
	for u in "$@"; do args="$args --upstream $u"; done
	/tmp/abl-engine serve --listen 127.0.0.1:$port --index $idx $args --cache 4096 >/tmp/serve-$port.log 2>&1 &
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
start_serve 5359 /tmp/rb.idx 127.0.0.1:5499 127.0.0.1:5401; SRV=$LASTPID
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
r=$(ask 127.0.0.1:5360 late.example.net 4000); chk "no live upstream -> SERVFAIL, not silence" "$(rc "$r")" 2
kill $S2 2>/dev/null

echo "== fuzz"
/tmp/dnstool fuzz $S 50000 >/tmp/fuzz.out; cat /tmp/fuzz.out
kill -0 $SRV 2>/dev/null && ok "serve alive after 50000 malformed packets" || bad "serve alive after fuzz" "process died"
chk "still blocks after fuzz" "$(rc "$(ask $S adsterra.com)")" 3
chk "still forwards after fuzz" "$(rc "$(ask $S afterfuzz.example.net)")" 0

echo "== kill -9 and restart (without procd: process start to first answer)"
kill -9 $SRV; sleep 1
t0=$(up_s); start_serve 5359 /tmp/rb.idx 127.0.0.1:5401; SRV=$LASTPID
waitfor $S adsterra.com 3 20 && ok "serve back" || bad "serve back" "no answer"
dt=$(( $(up_s) - t0 )); lt "restart to first answer (centiseconds, incl. the 1 s poll granularity)" "$dt" 250

echo "== all upstreams down, then back"
kill $ECHO; sleep 1
r=$(ask $S down1.example.net 6000); chk "SERVFAIL while no upstream answers" "$(rc "$r")" 2; lt "... within the total timeout (ms)" "$(ms "$r")" 3200
/tmp/dnstool echo 127.0.0.1:5401 2>/tmp/echo.log & ECHO=$!; PIDS="$PIDS $ECHO"
waitfor $S back.example.net 0 15 && ok "upstream recovered" || bad "upstream recovered" "still no answer after 15 s"

echo "== index handling"
head -c 5000 /tmp/real.idx > /tmp/rb.idx.new && mv /tmp/rb.idx.new /tmp/rb.idx; sleep 5
chk "truncated index rejected, old one kept" "$(rc "$(ask $S adsterra.com)")" 3
cp /tmp/real.idx /tmp/rb.idx.new && mv /tmp/rb.idx.new /tmp/rb.idx; sleep 5
chk "valid index accepted again" "$(rc "$(ask $S adsterra.com)")" 3
echo garbage > /tmp/bad.idx; rm -f /tmp/bad.idx.prev
start_serve 5361 /tmp/bad.idx 127.0.0.1:5401; S3=$LASTPID; sleep 2
kill -0 $S3 2>/dev/null && ok "serve with a broken index does not exit" || bad "broken index at start" "process exited"
chk "not ready -> SERVFAIL" "$(rc "$(ask 127.0.0.1:5361 anything.example.net)")" 2
cp /tmp/real.idx /tmp/bad.idx.new && mv /tmp/bad.idx.new /tmp/bad.idx
waitfor 127.0.0.1:5361 adsterra.com 3 10 && ok "not-ready serve picks up the first valid index" || bad "pickup of the first index" "no NXDOMAIN in 10 s"

echo "RESULT pass=$P fail=$F"
exit $F
