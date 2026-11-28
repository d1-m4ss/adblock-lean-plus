#!/bin/sh
# Tests with a real dnsmasq that the order of allow and block lines in a blockset does not change the answers:
# dnsmasq picks the longest matching domain, so an allowed subdomain of a blocked domain resolves and a blocked
# subdomain of an allowed domain stays blocked, whichever lines come first. adblock-lean-plus writes the allow lines
# first and the block lines sorted (abl-process.sh), adblock-lean upstream the other way round.
# Needs dnsmasq and nslookup (OpenWrt, a router or the rootfs container); runs dnsmasq on ports 5399/5400 only.
# usage: sh tests/test-allow-order.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

command -v dnsmasq >/dev/null || { echo "FAIL no dnsmasq"; exit 1; }
T="$(mktemp -d)" || exit 1
P1='' P2=''
trap 'kill ${P1} ${P2} 2>/dev/null; rm -rf "${T:?}"' EXIT
mkdir -p /var/run 2>/dev/null

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"
}

# the upstream: answers every name with 192.0.2.1
dnsmasq -k -p 5400 --no-resolv --no-hosts --listen-address=127.0.0.1 --bind-interfaces --address=/#/192.0.2.1 \
	--pid-file="${T}/up.pid" --user=root 2>"${T}/up.err" &
P1=$!

# 1: name; prints 'blocked' (NXDOMAIN), 'allowed' (the upstream's address) or what else came back
ask() {
	local out
	out="$(nslookup -type=a -port=5399 -timeout=2 -retry=1 "${1}" 127.0.0.1 2>&1)"
	case "${out}" in
		*NXDOMAIN*) echo blocked ;;
		*192.0.2.1*) echo allowed ;;
		*) echo "other: $(echo "${out}" | tail -n 2 | tr '\n' ' ')" ;;
	esac
}

ALLOW='server=/sub.blocked.example/example.org/#'
BLOCK='local=/ads.example.org/blocked.example/'

for order in allow-first allow-last
do
	if [ "${order}" = allow-first ]
	then printf '%s\n%s\n' "${ALLOW}" "${BLOCK}" > "${T}/blockset"
	else printf '%s\n%s\n' "${BLOCK}" "${ALLOW}" > "${T}/blockset"
	fi
	dnsmasq -k -p 5399 --no-resolv --no-hosts --listen-address=127.0.0.1 --bind-interfaces --server=127.0.0.1#5400 \
		--conf-file="${T}/blockset" --pid-file="${T}/f.pid" --user=root 2>"${T}/f.err" &
	P2=$!
	i=0
	until [ "$(ask blocked.example)" = blocked ] || [ "${i}" -ge 20 ]; do sleep 1; i=$((i+1)); done
	check "${order}: the blocked domain" "$(ask blocked.example)" blocked
	check "${order}: another subdomain of it" "$(ask x.blocked.example)" blocked
	check "${order}: its allowed subdomain" "$(ask sub.blocked.example)" allowed
	check "${order}: below the allowed subdomain" "$(ask deep.sub.blocked.example)" allowed
	check "${order}: the allowed domain" "$(ask example.org)" allowed
	check "${order}: a blocked subdomain of the allowed domain" "$(ask ads.example.org)" blocked
	check "${order}: below that blocked subdomain" "$(ask x.ads.example.org)" blocked
	check "${order}: a name in no list" "$(ask openwrt.org)" allowed
	kill "${P2}" 2>/dev/null; wait "${P2}" 2>/dev/null; P2=''
done

if [ "${fails}" = 0 ]
then echo "PASS ${n}/${n}"
else echo "FAIL ${fails}/${n}"; cat "${T}/up.err" "${T}/f.err" 2>/dev/null; exit 1
fi
