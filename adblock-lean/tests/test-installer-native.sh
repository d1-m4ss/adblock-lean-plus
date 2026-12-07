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
# the uninstaller sees the proxies behind the filter (else it removes them and leaves dnsmasq pointing at nothing)
for f in doh_ports is_proxy servers_of uses_proxies; do
	awk -v f="$f" 'index($0, f "() {") == 1 { p = 1 } p { print } p && /^}/ { exit }' "$B/uninstall.sh"
done > "$T/u.sh"
. "$T/u.sh" || exit 1
u() { uses_proxies cfg && echo yes || echo no; }
printf "127.0.0.1#5053\n127.0.0.1#5054\n" > "$T/uci-servers.saved"
SERVERS="127.0.0.1#5359"
check "uninstall: the proxies behind the filter are seen" "$(u)" yes
echo 9.9.9.9 > "$T/uci-servers.saved"
check "uninstall: plain servers behind the filter" "$(u)" no
# a removal that stops half way puts the filter back; while it runs, a start of the blocker does not
awk '$0 == "restore_dhcp() {" { p = 1 } p { print } p && /^}/ { exit }' "$B/uninstall.sh" > "$T/r.sh"
awk '$0 == "native_dns_ensure()" { p = 1 } p { print } p && /^}/ { exit }' "$B/adblock-lean/usr/lib/adblock-lean/abl-native.sh" > "$T/e.sh"
. "$T/r.sh" && . "$T/e.sh" || exit 1
say() { echo "$*"; }
rr() { ( uci() { :; }; cp() { :; }; resolves() { [ "${DEAD:-0}" = 0 ]; }; sh() { echo "sh $2" >> "$T/calls"; }; DHCP_BAK="$T/bak"; : > "$T/calls"; refilter=$1; restore_dhcp >/dev/null; cat "$T/calls" ); }
check "abort after the filter was taken out: applied again" "$(rr 1)" "sh apply"
check "abort without the filter: not applied" "$(rr 0)" ""
check "the filter back but names do not resolve: taken out again" "$(DEAD=1; rr 1)" "sh apply
sh revert"
e() { ( sh() { echo "$2" >> "$T/calls"; [ "$2" != apply ] || return 1; }; ABL_ENGINE_BIN=/bin/sh ABL_UNINSTALL_MARK="$T/mark"; : > "$T/calls"; native_dns_ensure; echo $(cat "$T/calls") ); }
echo $$ > "$T/mark"
check "while the uninstaller runs: not applied" "$(e)" status
echo 999999 > "$T/mark"
check "a mark left behind does not block" "$(e)" "status apply"
rm -f "$T/mark"
check "no mark at all does not block" "$(e)" "status apply"
if [ "$fails" = 0 ]; then echo "PASS $n/$n"; else echo "FAIL $fails/$n"; exit 1; fi
