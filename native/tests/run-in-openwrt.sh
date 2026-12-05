#!/bin/sh
# Runs the differential tests in the same tool environment as the router (OpenWrt rootfs: BusyBox wc/tr, GNU sed from the
# `sed` package, gawk, coreutils-sort). Needs docker, a static x86_64 musl build of abl-engine and fixture directories.
# usage: sh run-in-openwrt.sh <openwrt-version e.g. 25.12.6> <repo-dir> <abl-engine-x86_64> <domains.txt> [extra fixture dir ...]
V="${1:?}"; REPO="${2:?}"; ENG="${3:?}"; DOMS="${4:?}"; shift 4
EXTRA=""; for d in "$@"; do EXTRA="${EXTRA} -v ${d}:/x/$(basename "${d}"):ro"; done
docker run --rm --platform linux/amd64 -v "${REPO}":/src:ro -v "${ENG}":/engine:ro -v "${DOMS}":/domains.txt:ro ${EXTRA} \
	"openwrt/rootfs:x86_64-${V}" sh -c '
	mkdir -p /var/lock /tmp
	apk add --no-cache bash gawk coreutils-sort sed diffutils python3 >/tmp/apk.log 2>&1 || { tail -5 /tmp/apk.log; exit 1; }
	export SED_CMD=/usr/libexec/sed-gnu
	P=/src/adblock-lean/usr/lib/adblock-lean/abl-process.sh
	rc=0
	bash /src/native/tests/diff-part.sh $P /engine /src/native/tests/fixtures $(ls -d /x/* 2>/dev/null) || rc=1
	bash /src/native/tests/diff-build.sh $P /engine /domains.txt || rc=1
	exit $rc'
