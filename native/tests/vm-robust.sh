cd /tmp
/tmp/dnstool echo 127.0.0.1:5401 2>/tmp/echo.log &
ECHO=$!
/tmp/abl-engine serve --listen 127.0.0.1:5359 --index /tmp/real.idx --upstream 127.0.0.1:5401 --upstream 127.0.0.1:5499 --cache 4096 >/tmp/serve.log 2>&1 &
SRV=$!
sleep 1
chk() { dig -4 @127.0.0.1 -p 5359 "$1" A +noall +comments +answer +time=2 +tries=1 | grep -E "status|IN" | tr "\n" " " | cut -c1-120; echo; }
echo "== baseline"; chk adsterra.com; chk ok.example.org
echo "== fuzz 50000 packets"; /tmp/dnstool fuzz 127.0.0.1:5359 50000
kill -0 $SRV && echo "serve alive after fuzz" || echo "SERVE DIED"
chk adsterra.com; chk ok2.example.org
grep -E "VmRSS|VmHWM" /proc/$SRV/status | tr "\n" " "; echo
echo "== kill -9 and restart time"
kill -9 $SRV; sleep 1
T0=$(date +%s%N 2>/dev/null)
/tmp/abl-engine serve --listen 127.0.0.1:5359 --index /tmp/real.idx --upstream 127.0.0.1:5401 --cache 4096 >/tmp/serve.log 2>&1 &
SRV=$!
n=0; until dig -4 @127.0.0.1 -p 5359 adsterra.com A +short +time=1 +tries=1 >/dev/null 2>&1 && dig -4 @127.0.0.1 -p 5359 adsterra.com A +noall +comments +time=1 +tries=1 | grep -q NXDOMAIN; do n=$((n+1)); [ $n -gt 50 ] && break; done
echo "back after $n retries; $(( ($(date +%s%N) - T0) / 1000000 )) ms (date ns support: ${T0:-none})"
echo "== upstream list: dead first (5499), alive second; cache cold"
for i in 1 2 3; do /usr/bin/time -f "%es" dig -4 @127.0.0.1 -p 5359 dead$i.example.net A +short +time=3 +tries=1 2>&1 | tr "\n" " "; done; echo
echo "== all upstreams down"
kill $ECHO; sleep 1
dig -4 @127.0.0.1 -p 5359 down1.example.net A +noall +comments +time=5 +tries=1 | grep -E "status|timed"
/tmp/dnstool echo 127.0.0.1:5401 2>/tmp/echo.log &
ECHO=$!
sleep 12
echo "after upstream returns:"; chk back.example.net
kill $SRV $ECHO
