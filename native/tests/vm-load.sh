#!/bin/sh
# Criterion 4 and RAM: load (3 clients, uncached names) while the index is swapped every 3 s and a probe asks a blocked
# name every 10 ms. The probe must never see a wrong answer or a loss. Needs /tmp: abl-engine dnstool real.idx.
cd /tmp || exit 2
P=0; F=0
ok()  { P=$((P+1)); echo "PASS  $1"; }
bad() { F=$((F+1)); echo "FAIL  $1 ($2)"; }
echo "adsterra.com
swap.example" | /tmp/abl-engine mkindex /tmp/load-b.idx
cp /tmp/real.idx /tmp/load.idx
/tmp/dnstool echo 127.0.0.1:5401 2>/dev/null & E=$!
/tmp/abl-engine serve --listen 127.0.0.1:5359 --index /tmp/load.idx --upstream 127.0.0.1:5401 --cache 4096 --stats counts --marker "" >/tmp/load-serve.log 2>&1 & S=$!
sleep 2
pss() { awk '/^Pss:/{t+=$2} END{print t}' /proc/$S/smaps 2>/dev/null; }
echo "PSS after start (kB): $(pss)  RSS: $(awk '/VmRSS/{print $2}' /proc/$S/status)"
( i=0; while [ $i -lt 5 ]; do cp /tmp/load-b.idx /tmp/load.idx.new; mv /tmp/load.idx.new /tmp/load.idx; sleep 3; cp /tmp/real.idx /tmp/load.idx.new; mv /tmp/load.idx.new /tmp/load.idx; sleep 3; i=$((i+1)); done ) &
SW=$!
/tmp/dnstool probe 127.0.0.1:5359 adsterra.com 30 10 3 > /tmp/load-probe.out & PR=$!
/tmp/dnstool bench 127.0.0.1:5359 60000 > /tmp/load-b1.out & B1=$!
/tmp/dnstool bench 127.0.0.1:5359 60000 > /tmp/load-b2.out & B2=$!
/tmp/dnstool bench 127.0.0.1:5359 60000 > /tmp/load-b3.out & B3=$!
sleep 15
echo "PSS under load, mid-swap (kB): $(pss)  HWM: $(awk '/VmHWM/{print $2}' /proc/$S/status)"
wait $PR $B1 $B2 $B3 $SW
cat /tmp/load-probe.out /tmp/load-b1.out /tmp/load-b2.out /tmp/load-b3.out
grep -q "wrong_rcode=0 lost=0" /tmp/load-probe.out && ok "probe: no wrong answer and no loss during 10 index swaps under load" || bad "probe" "$(cat /tmp/load-probe.out)"
for f in /tmp/load-b1.out /tmp/load-b2.out /tmp/load-b3.out; do grep -q "fails=0 " $f && ok "load client without a failure ($f)" || bad "load client $f" "$(cat $f)"; done
echo "reloads in the log: $(grep -c 'index reloaded' /tmp/load-serve.log)"
[ "$(grep -c 'index reloaded' /tmp/load-serve.log)" -ge 8 ] && ok "the swaps were picked up" || bad "swaps" "$(grep -c 'index reloaded' /tmp/load-serve.log) reloads"
echo "HWM at the end (kB): $(awk '/VmHWM/{print $2}' /proc/$S/status)  threads: $(awk '/Threads/{print $2}' /proc/$S/status)  fds: $(ls /proc/$S/fd | wc -l)"
kill $S $E 2>/dev/null
echo "RESULT pass=$P fail=$F"
exit $F
