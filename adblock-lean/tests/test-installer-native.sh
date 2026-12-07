#!/bin/sh
# The installer's view of dnsmasq's upstreams (uses_doh in tools/remote-install.sh): a router behind the native filter
# counts as using the DoH proxies, so an update leaves its upstreams alone.
# usage: sh tests/test-installer-native.sh   Prints one line per failed check and 'PASS n/n' or 'FAIL k/n'.
B="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T:?}"' EXIT
n=0 fails=0
check() { n=$((n+1)); [ "$2" = "$3" ] && return 0; fails=$((fails+1)); printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "$1" "$3" "$2"; }
for f in doh_ports plain_upstreams local_only uses_doh; do
	awk -v f="$f" '$0 == f "() {" { p = 1 } p { print } p && /^}/ { exit }' "$B/tools/remote-install.sh"
done > "$T/f.sh"
. "$T/f.sh" || exit 1
CFG="$T" DOH_CFG="$B/config/https-dns-proxy" STAGE="$B" INSTANCE=cfg
uci() { case "$3" in *.noresolv) echo "$NORESOLV" ;; *.server) echo "$SERVERS" ;; esac; }
r() { uses_doh && echo yes || echo no; }
set -f
NORESOLV=1
SERVERS="127.0.0.1#5053 127.0.0.1#5054 127.0.0.1#5055"
check "the DoH proxies" "$(r)" yes
SERVERS="/pool.ntp.org/1.1.1.1 127.0.0.1#5359"
check "the filter's port without the native change" "$(r)" no
: > "$T/uci-servers.saved"
check "behind the native filter" "$(r)" yes
: > "$T/forwarder.conf"
check "without DoH (the forwarder): not the proxies" "$(r)" no
check "  nor local proxies (no time server question)" "$(local_only && echo yes || echo no)" no
rm -f "$T/forwarder.conf"
SERVERS="127.0.0.1#5359 127.0.0.1#5300"
check "the filter next to another server" "$(r)" no
SERVERS="1.1.1.1"
check "a plain server" "$(r)" no
if [ "$fails" = 0 ]; then echo "PASS $n/$n"; else echo "FAIL $fails/$n"; exit 1; fi
