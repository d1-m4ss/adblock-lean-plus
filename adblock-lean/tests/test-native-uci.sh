#!/bin/sh
# Tests abl-native-uci.sh (apply/revert of the dnsmasq 'server' list) on a copy of /etc/config/dhcp with the real uci.
# usage: sh tests/test-native-uci.sh   (runs on OpenWrt, only in a temporary directory)
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.
B="$(cd "$(dirname "$0")/.." && pwd)"
command -v uci >/dev/null 2>&1 || { echo "SKIP: no uci"; exit 0; }
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T}"' EXIT
S="${B}/usr/lib/adblock-lean/abl-native-uci.sh"
n=0 fails=0
check() { n=$((n+1)); [ "${2}" = "${3}" ] && return 0; fails=$((fails+1)); printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"; }
mkdir -p "${T}/conf" "${T}/bin"
printf '#!/bin/sh\n[ "$1" = --version ] && echo abl-engine-test\n' > "${T}/bin/engine"; chmod +x "${T}/bin/engine"
run() { ABL_UCI_CONFDIR="${T}/conf" ABL_UCI_PRIV="${T}/priv" ABL_ENGINE_UPSTREAMS="${T}/ups" ABL_ENGINE_UCI_SAVED="${T}/saved" ABL_ENGINE_CS_SAVED="${T}/cs" ABL_ENGINE_BIN="${T}/bin/engine" sh "${S}" "${1}" 2>&1; }
servers() { uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].server; }
fresh() { # 1: servers (space separated), 2: noresolv
	rm -rf "${T}/priv" "${T}/ups" "${T}/saved" "${T}/cs" "${T}/noresolv.saved" "${T}/forwarder.conf"
	printf "config dnsmasq\n\toption noresolv '%s'\n\toption cachesize '1000'\n" "${2:-1}" > "${T}/conf/dhcp"
	for s in ${1}; do printf "\tlist server '%s'\n" "${s}" >> "${T}/conf/dhcp"; done
	printf "config dhcp 'lan'\n\toption interface 'lan'\n" >> "${T}/conf/dhcp"
	rm -f "${T}/conf/https-dns-proxy"
}
fresh "127.0.0.1#5053 127.0.0.1#5054 /lan.example/10.0.0.1 127.0.0.1#5055"
check "status before" "$(run status)" "not applied"
check "apply" "$(run apply)" "applied"
check "servers after apply" "$(servers)" "/lan.example/10.0.0.1 127.0.0.1#5359"
check "upstreams file" "$(tr '\n' ' ' < "${T}/ups")" "127.0.0.1:5053 127.0.0.1:5054 127.0.0.1:5055 "
check "other options kept" "$(uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].cachesize) $(uci -c "${T}/conf" -q get dhcp.lan.interface)" "0 lan"
check "old cachesize saved" "$(cat "${T}/cs")" "1000"
check "status after" "$(run status)" "applied"
check "apply again is a no-op" "$(run apply)" "already applied"
check "revert" "$(run revert)" "reverted"
check "servers after revert (the domain server stays, the proxies are back)" "$(servers)" "/lan.example/10.0.0.1 127.0.0.1#5053 127.0.0.1#5054 127.0.0.1#5055"
check "cachesize back after revert" "$(uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].cachesize)" "1000"
check "saved file removed" "$([ -e "${T}/saved" ] && echo left || echo gone)" "gone"
check "revert again is a no-op" "$(run revert)" "not applied"
# an earlier apply (no cachesize.saved, cachesize still the original): the second apply moves the cache setting only
fresh "127.0.0.1#5053"; run apply >/dev/null; rm -f "${T}/cs"; uci -c "${T}/conf" set dhcp.@dnsmasq[0].cachesize=1000; uci -c "${T}/conf" commit dhcp
check "apply on an applied router moves cachesize" "$(run apply)" "applied (cachesize moved)"
check "  saved" "$(cat "${T}/cs") $(uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].cachesize)" "1000 0"
check "  a third apply is a no-op" "$(run apply)" "already applied"
run revert >/dev/null; check "  revert gives 1000 back" "$(uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].cachesize)" "1000"
# a second apply after a manual server revert must keep the original cachesize
fresh "127.0.0.1#5053"; run apply >/dev/null; uci -c "${T}/conf" -q delete dhcp.@dnsmasq[0].server; uci -c "${T}/conf" add_list dhcp.@dnsmasq[0].server=127.0.0.1#5053; uci -c "${T}/conf" commit dhcp
run apply >/dev/null; check "original cachesize survives a second apply" "$(cat "${T}/cs")" "1000"
fresh "127.0.0.1#5053"; uci -c "${T}/conf" set dhcp.@dnsmasq[0].dnssec=1; uci -c "${T}/conf" commit dhcp
out="$(run apply)"; check "refused with dnssec" "$(servers)" "127.0.0.1#5053"
# the servers put back by hand, then revert: cachesize and the saved files must not stay behind
fresh "127.0.0.1#5053"; run apply >/dev/null; uci -c "${T}/conf" -q delete dhcp.@dnsmasq[0].server; uci -c "${T}/conf" add_list dhcp.@dnsmasq[0].server=127.0.0.1#5053; uci -c "${T}/conf" commit dhcp
check "revert after a manual revert of the servers" "$(run revert)" "reverted (cachesize only)"
check "  cachesize back, saved files gone" "$(uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].cachesize) $([ -e "${T}/cs" ] || [ -e "${T}/saved" ] && echo left || echo gone)" "1000 gone"
# the filter next to another general server, and no general server at all: the saved list comes back, nothing is lost
fresh "127.0.0.1#5053 127.0.0.1#5054"; run apply >/dev/null; uci -c "${T}/conf" add_list dhcp.@dnsmasq[0].server=9.9.9.9; uci -c "${T}/conf" commit dhcp
check "revert with the filter and another server" "$(run revert)" "reverted"
check "  proxies back" "$(uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].server)" "127.0.0.1#5053 127.0.0.1#5054"
fresh "127.0.0.1#5053"; run apply >/dev/null; uci -c "${T}/conf" -q delete dhcp.@dnsmasq[0].server; uci -c "${T}/conf" commit dhcp
check "revert with no general server" "$(run revert)" "reverted"
check "  proxy back" "$(uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].server)" "127.0.0.1#5053"
# dnssec on an already applied router: refused before anything changes
fresh "127.0.0.1#5053"; run apply >/dev/null; uci -c "${T}/conf" set dhcp.@dnsmasq[0].dnssec=1; uci -c "${T}/conf" set dhcp.@dnsmasq[0].cachesize=500; uci -c "${T}/conf" commit dhcp; rm -f "${T}/cs"
run apply >/dev/null; check "dnssec refused also when applied" "$(uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].cachesize)" "500"
# refusals: nothing changes
# without loopback proxies: the forwarder on 5300 asks what dnsmasq used before
conf() { grep -E '^(server|no-resolv|resolv-file)' "${T}/forwarder.conf" | tr '\n' ' '; }
nr() { uci -c "${T}/conf" -q get dhcp.@dnsmasq[0].noresolv; }
rm -f "${T}/forwarder.conf"; fresh "" 0
check "the internet connection's DNS: applied" "$(run apply)" "applied"
check "  dnsmasq on the filter" "$(servers) $(nr)" "127.0.0.1#5359 1"
check "  filter asks the forwarder" "$(cat "${T}/ups")" "127.0.0.1:5300"
check "  forwarder reads the connection's resolv file" "$(conf)" "resolv-file=/tmp/resolv.conf.d/resolv.conf.auto "
check "  revert" "$(run revert)" "reverted"
check "  as before" "$(servers)|$(nr)|$([ -e "${T}/forwarder.conf" ] && echo left || echo gone)" "|0|gone"
fresh "8.8.8.8"; run apply >/dev/null
check "plain servers: the forwarder asks them" "$(conf)" "server=8.8.8.8 no-resolv "
run revert >/dev/null; check "  back" "$(servers) $(nr)" "8.8.8.8 1"
fresh "/only.example/1.1.1.1"; run apply >/dev/null; check "refused: noresolv and no general server" "$(servers)" "/only.example/1.1.1.1"
fresh "127.0.0.1#5053"; run apply >/dev/null; check "loopback proxies: no forwarder" "$([ -e "${T}/forwarder.conf" ] && echo left || echo none)" "none"
# from the forwarder to the proxies (an update which adds DoH): the original noresolv is kept for revert
fresh "" 0; run apply >/dev/null; uci -c "${T}/conf" -q delete dhcp.@dnsmasq[0].server; uci -c "${T}/conf" add_list dhcp.@dnsmasq[0].server=127.0.0.1#5053; uci -c "${T}/conf" commit dhcp
run apply >/dev/null; check "switch to the proxies: no forwarder, original noresolv kept" "$([ -e "${T}/forwarder.conf" ] && echo left || echo none) $(cat "${T}/noresolv.saved")" "none 0"
# the filter's entry removed by hand: apply uses what was there before
fresh "127.0.0.1#5053"; run apply >/dev/null; uci -c "${T}/conf" -q delete dhcp.@dnsmasq[0].server; uci -c "${T}/conf" commit dhcp
check "apply after the entry was removed by hand" "$(run apply) $(cat "${T}/ups")" "applied 127.0.0.1:5053"
fresh "127.0.0.1#5053"; printf "config https-dns-proxy 'config'\n\toption dnsmasq_config_update '*'\n" > "${T}/conf/https-dns-proxy"
run apply >/dev/null; check "refused: https-dns-proxy rewrites the list" "$(servers)" "127.0.0.1#5053"
fresh "127.0.0.1#5053"; printf "config https-dns-proxy 'config'\n\toption dnsmasq_config_update '-'\n" > "${T}/conf/https-dns-proxy"
check "allowed with '-'" "$(run apply)" "applied"
fresh "127.0.0.1#5053"; ABL_ENGINE_BIN_SAVE=1; mv "${T}/bin/engine" "${T}/bin/engine.off"
run apply >/dev/null; check "refused: no binary" "$(servers)" "127.0.0.1#5053"
mv "${T}/bin/engine.off" "${T}/bin/engine"
# a revert works without the binary (this is what the early boot does)
fresh "127.0.0.1#5053 127.0.0.1#5054"; run apply >/dev/null; mv "${T}/bin/engine" "${T}/bin/engine.off"
check "revert without binary" "$(run revert)" "reverted"
check "servers back" "$(servers)" "127.0.0.1#5053 127.0.0.1#5054"
# other pending changes (LuCI) are not committed by us
mv "${T}/bin/engine.off" "${T}/bin/engine"; fresh "127.0.0.1#5053"
uci -c "${T}/conf" set dhcp.lan.interface=other   # pending, not committed (default delta dir)
run apply >/dev/null
check "foreign pending change not committed" "$(grep -c "interface 'other'" "${T}/conf/dhcp")" "0"
uci -c "${T}/conf" revert dhcp 2>/dev/null
[ "${fails}" = 0 ] && echo "PASS ${n}/${n}" || echo "FAIL ${fails}/${n}"
[ "${fails}" = 0 ]
