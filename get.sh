#!/bin/sh
# Adds the adblock-lean-plus package feed to the router and installs the packages:
#
#   wget -qO /tmp/get.sh https://raw.githubusercontent.com/d1-m4ss/adblock-lean-plus/main/get.sh && sh /tmp/get.sh
#
# After that everything goes through apk:
#   update:  apk update && apk upgrade adblock-lean-plus luci-app-adblock-lean-plus
#   remove:  apk del luci-app-adblock-lean-plus adblock-lean-plus
# SPDX-License-Identifier: GPL-2.0-only
# All in a function that runs after the whole file is read: a half downloaded script does nothing.
main() {
	feed=${ABLP_FEED:-https://d1-m4ss.github.io/adblock-lean-plus}
	key=/etc/apk/keys/adblock-lean-plus.pem
	list=/etc/apk/repositories.d/customfeeds.list
	[ -f /etc/openwrt_release ] || { echo "Run this on the OpenWrt router (ssh root@192.168.1.1)."; return 1; }
	. /etc/openwrt_release
	command -v apk >/dev/null || { echo "adblock-lean-plus needs OpenWrt 25.12 or newer (apk)."; return 1; }
	case "${DISTRIB_ARCH:-}" in
		aarch64_*|mipsel_24kc) ;;
		*) echo "adblock-lean-plus is for aarch64 (ARM64) and mipsel_24kc (MT7621) routers only; this one is ${DISTRIB_ARCH:-unknown}."; return 1 ;;
	esac
	if [ -e /etc/init.d/adblock-lean ] && ! grep -q '^ABL_UPD_CHANNEL=local-fork' /etc/init.d/adblock-lean; then
		echo "Another adblock-lean is installed: remove it first (/etc/init.d/adblock-lean uninstall)."; return 1
	fi
	[ -z "$(uci -q changes dhcp)" ] || { echo "/etc/config/dhcp has uncommitted changes: 'uci commit dhcp' or 'uci revert dhcp' first."; return 1; }

	echo "Adding the package feed ..."
	if ! wget -q -T 30 -O /tmp/ablp-key.pem "$feed/adblock-lean-plus.pem" || ! grep -q 'BEGIN PUBLIC KEY' /tmp/ablp-key.pem; then
		echo "ERROR: could not download $feed/adblock-lean-plus.pem (is the router online and does DNS work?)"
		rm -f /tmp/ablp-key.pem
		return 1
	fi
	line=$feed/apk/$DISTRIB_ARCH/packages.adb
	# a feed line that does not work would make every later 'apk update' fail
	if ! wget -q -T 30 -O /dev/null "$line"; then
		echo "ERROR: no packages for $DISTRIB_ARCH at $line"
		rm -f /tmp/ablp-key.pem
		return 1
	fi
	mkdir -p "${key%/*}" && mv /tmp/ablp-key.pem "$key" && chmod 644 "$key" || return 1
	grep -qxF "$line" "$list" 2>/dev/null || echo "$line" >> "$list" || return 1

	pkgs=adblock-lean-plus
	[ ! -d /www/luci-static ] || pkgs="$pkgs luci-app-adblock-lean-plus"
	# not 'apk add -u': that also upgrades the system packages these depend on
	# apk update fails if any feed can not be read, also one that has nothing to do with these packages
	apk update || echo "WARNING: not every package feed could be read, trying to install anyway"
	apk add $pkgs && apk upgrade $pkgs || return 1
	case "$0" in /tmp/get.sh) rm -f "$0" ;; esac
	return 0
}
{ main "$@"; exit $?; }
