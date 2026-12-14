#!/bin/sh
# Builds the apk packages and the signed index of the adblock-lean-plus feed. Runs inside an Alpine container
# (apk-tools 3), as root, so that the files in the packages belong to root:
#   docker run --rm -v "$PWD:/src:ro" -v "<dir with the engines>:/eng:ro" -v "<dir with key.pem>:/key:ro" \
#     -v "<output>:/out" alpine:3.25 sh /src/tools/build-feed.sh /eng /key/key.pem /out
# /eng holds abl-engine-aarch64-musl and/or abl-engine-mipsel-musl (tools/native-build.sh); packages are made for the
# OpenWrt arches of each binary that is there. A single file as the first argument is taken as the aarch64 engine.
# Output: /out/adblock-lean-plus.pem (public key) and /out/apk/<arch>/{packages.adb,*.apk}
# SPDX-License-Identifier: GPL-2.0-only
set -eu
eng=${1:?directory with the engine binaries} key=${2:?private key} out=${3:?output directory}
src=$(cd "$(dirname "$0")/.." && pwd)
# OpenWrt package arch -> engine binary. mipsel_24kc: MT7621 (ramips/mt7621) and the other 32-bit little-endian MIPS targets
ARCH_MAP='aarch64_cortex-a53:aarch64 aarch64_cortex-a72:aarch64 aarch64_cortex-a76:aarch64 aarch64_generic:aarch64
mipsel_24kc:mipsel'
engine_for() { # engine name (aarch64|mipsel) -> path, or nothing when that binary was not built
	if [ -f "$eng" ]; then
		[ "$1" = aarch64 ] && echo "$eng"
	elif [ -f "$eng/abl-engine-$1-musl" ]; then
		echo "$eng/abl-engine-$1-musl"
	fi
	return 0
}
command -v openssl >/dev/null || apk add -q openssl
ver=$(sed -n 's/^ABL_VERSION=//p' "$src/adblock-lean/adblock-lean")-r1
[ "$ver" != -r1 ] || { echo "no ABL_VERSION" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

put() { # mode source destination-in-package
	mkdir -p "$work/$pkg$(dirname "$3")"
	cp "$2" "$work/$pkg$3"
	chmod "$1" "$work/$pkg$3"
}

pkg=engine
put 755 "$src/adblock-lean/adblock-lean" /etc/init.d/adblock-lean
put 755 "$src/adblock-lean/etc/init.d/abl-engine" /etc/init.d/abl-engine
put 644 "$src/adblock-lean/etc/adblock-lean/99-abl-hotplug.sh" /etc/adblock-lean/99-abl-hotplug.sh
for f in "$src"/adblock-lean/usr/lib/adblock-lean/*.sh; do put 644 "$f" "/usr/lib/adblock-lean/${f##*/}"; done
put 644 "$src/config/https-dns-proxy" /usr/share/adblock-lean/https-dns-proxy

pkg=luci
L=$src/luci-app/luci-app-adblock-lean
put 755 "$L/root/usr/libexec/rpcd/luci.adblock-lean" /usr/libexec/rpcd/luci.adblock-lean
put 644 "$L/root/usr/share/rpcd/acl.d/luci-app-adblock-lean.json" /usr/share/rpcd/acl.d/luci-app-adblock-lean.json
put 644 "$L/root/usr/share/luci/menu.d/luci-app-adblock-lean.json" /usr/share/luci/menu.d/luci-app-adblock-lean.json
for f in "$L"/htdocs/luci-static/resources/view/adblock-lean/*.js; do put 644 "$f" "/www/luci-static/resources/view/adblock-lean/${f##*/}"; done

script() { # file body
	printf '#!/bin/sh\n[ -z "${IPKG_INSTROOT:-}" ] || exit 0\n[ -f /etc/openwrt_release ] || exit 0\n%s\nexit 0\n' "$2" > "$work/$1"
}
script post-install 'sh /usr/lib/adblock-lean/abl-pkg.sh install'
script post-upgrade 'sh /usr/lib/adblock-lean/abl-pkg.sh upgrade'
# a running list update is left to finish before its scripts are installed over, replaced or removed
wait_update='i=0
busy() {
	for f in /tmp/abl-pid/adblock-lean.pid /tmp/abl-pid-encdns.lock/pid; do
		p=$(cut -d" " -f1 "$f" 2>/dev/null) && [ -n "$p" ] && kill -0 "$p" 2>/dev/null && return 0
	done
	return 1
}
while busy && [ "$i" -lt 600 ]; do sleep 5; i=$((i + 5)); done'
script pre-install "$wait_update"
script pre-upgrade "$wait_update"
script pre-deinstall "$wait_update
sh /usr/lib/adblock-lean/abl-pkg.sh remove"
script luci-reload 'rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
/etc/init.d/rpcd reload'

info() { printf '%s\n' --info "name:$1" --info "version:$ver" --info "arch:$2" --info "license:GPL-2.0-only" \
	--info "url:https://github.com/d1-m4ss/adblock-lean-plus"; }

mkdir -p "$out/apk"
built=
for am in $ARCH_MAP; do
	arch=${am%%:*}
	bin=$(engine_for "${am#*:}")
	[ -n "$bin" ] || { echo "no ${am#*:} engine: skipping $arch"; continue; }
	# the engine package's files, with this arch's binary
	pkg=engine; put 755 "$bin" /usr/libexec/adblock-lean/abl-engine
	d=$out/apk/$arch
	rm -rf "$d"; mkdir -p "$d"
	IFS='
'
	apk mkpkg $(info adblock-lean-plus "$arch") --info "description:DNS ad blocker for dnsmasq with a small DNS filter" \
		--info "depends:gawk sed coreutils-sort" \
		--script "pre-install:$work/pre-install" --script "post-install:$work/post-install" --script "pre-upgrade:$work/pre-upgrade" \
		--script "post-upgrade:$work/post-upgrade" --script "pre-deinstall:$work/pre-deinstall" \
		--files "$work/engine" --output "$d/adblock-lean-plus-$ver.apk"
	apk mkpkg $(info luci-app-adblock-lean-plus noarch) --info "description:LuCI pages for adblock-lean-plus" \
		--info "depends:adblock-lean-plus luci-base rpcd" \
		--script "post-install:$work/luci-reload" --script "post-upgrade:$work/luci-reload" \
		--script "post-deinstall:$work/luci-reload" \
		--files "$work/luci" --output "$d/luci-app-adblock-lean-plus-$ver.apk"
	unset IFS
	( cd "$d" && apk mkndx --allow-untrusted --sign-key "$key" --output packages.adb ./*.apk )
	built="$built $arch"
done
[ -n "$built" ] || { echo "no engine binary found in $eng" >&2; exit 1; }
openssl ec -in "$key" -pubout -out "$out/adblock-lean-plus.pem" 2>/dev/null
echo "built $ver for$built"
