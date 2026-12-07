#!/bin/sh
# The Encrypted DNS switch: DNS servers the user entered are put aside when it is turned on and come back when off.
# usage: sh tests/test-pkg-dns.sh   Prints one line per failed check and 'PASS n/n' or 'FAIL k/n'.
B="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T:?}"' EXIT
n=0 fails=0
check() { n=$((n+1)); [ "$2" = "$3" ] && return 0; fails=$((fails+1)); printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "$1" "$3" "$2"; }
for f in is_proxy upstreams doh_active dns_to_proxies dns_from_proxies; do
	awk -v f="$f() {" '$0 == f { p = 1 } p { print } p && /^}/ { exit }' "$B/adblock-lean/usr/lib/adblock-lean/abl-pkg.sh"
done > "$T/f.sh"
. "$T/f.sh" || exit 1

CFG=$T INSTANCE=main PORT=53 NTP_DNS=1.1.1.1 FALLBACK_DNS=1.1.1.1
DHCP_BAK=$T/bak NTP_MARK=$T/ntp DOH_REPLACED=$T/replaced
say() { printf '%s\n' "$*"; }
warn() { :; }
doh_ports() { printf '5053\n5054\n'; }
resolves() { :; }
restart_dnsmasq() { :; }
restore_dhcp() { :; }
ntp_missing() { :; }
cp() { :; }
uci() {
	[ "$1" != -q ] || shift
	case "$1 ${2:-}" in
		'get '*.server) [ -s "$T/server" ] && echo $(cat "$T/server") ;;
		'get '*.noresolv) [ -s "$T/noresolv" ] && cat "$T/noresolv" ;;
		'add_list '*) printf '%s\n' "${2#*=}" >> "$T/server" ;;
		'del_list '*) grep -vxF -- "${2#*=}" "$T/server" > "$T/server.new"; mv "$T/server.new" "$T/server" ;;
		'set '*) echo "${2#*=}" > "$T/noresolv" ;;
		'delete '*) rm -f "$T/noresolv" ;;
		'commit '*) ;;
	esac
}
start() { # noresolv|- server...
	rm -f "$T/noresolv" "$DOH_REPLACED"
	[ "$1" = - ] || echo "$1" > "$T/noresolv"
	shift
	: > "$T/server"
	for s; do echo "$s" >> "$T/server"; done
}
state() { echo "$(uci get d.main.noresolv || echo -) $(uci get d.main.server)"; }
proxies='127.0.0.1#5053 127.0.0.1#5054'

start - 9.9.9.9 /lan/192.168.1.1
dns_to_proxies >/dev/null
check "on: own server replaced, per-domain one kept" "$(state)" "1 /lan/192.168.1.1 $proxies"
check "on: active" "$(doh_active && echo yes)" yes
dns_to_proxies >/dev/null
dns_from_proxies >/dev/null
check "off after on twice: own server back, no noresolv" "$(state)" "- /lan/192.168.1.1 9.9.9.9"
check "off: nothing left to restore" "$(ls "$DOH_REPLACED" 2>/dev/null)" ""

start 1 9.9.9.9 149.112.112.112
dns_to_proxies >/dev/null
dns_from_proxies >/dev/null
check "noresolv of the user comes back" "$(state)" "1 9.9.9.9 149.112.112.112"

start -
dns_to_proxies >/dev/null
check "no own servers: nothing put aside" "$(ls "$DOH_REPLACED" 2>/dev/null)" ""
dns_from_proxies >/dev/null
check "no own servers: back to the internet connection's" "$(state)" "- "

[ "$fails" = 0 ] && echo "PASS $n/$n" || echo "FAIL $fails/$n"
[ "$fails" = 0 ]
