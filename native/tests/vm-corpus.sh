#!/bin/sh
# Stop criterion 3: the filter and dnsmasq (local=/d/ for blocks, server=/d/# for exceptions) give the same answers
# for a corpus (blocks, subdomains, parents, exceptions, random). Needs in /tmp/corpus: typed-sub.txt dnsmasq.conf corpus.txt
# and in /tmp: abl-engine dnstool. Exit code = 1 when any answer differs.
cd /tmp/corpus || exit 2
/tmp/dnstool echo 127.0.0.1:5401 2>/dev/null & E=$!
/tmp/abl-engine mkindex /tmp/corpus/c.idx < typed-sub.txt || exit 2
/tmp/abl-engine serve --listen 127.0.0.1:5359 --index /tmp/corpus/c.idx --upstream 127.0.0.1:5401 --cache 0 --marker "" >/tmp/corpus/serve.log 2>&1 & S=$!
dnsmasq -C /tmp/corpus/dnsmasq.conf -k >/tmp/corpus/dnsmasq.log 2>&1 & D=$!
sleep 25   # dnsmasq reads 300000 rules
/tmp/dnstool ask 127.0.0.1:5420 warm.example.net 3000 >/dev/null
/tmp/dnstool corpus 127.0.0.1:5359 127.0.0.1:5420 /tmp/corpus/corpus.txt | tee /tmp/corpus/result.txt
kill $S $D $E 2>/dev/null
grep -q "different=0" /tmp/corpus/result.txt
