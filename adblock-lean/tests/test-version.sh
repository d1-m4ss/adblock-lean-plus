#!/bin/sh
# Tests the version string of adblock-lean-plus: a release date YYYY.MM.DD (a second release on one day: .N), read the
# way the web page reads it, and tools/release.sh that sets it.
# usage: sh tests/test-version.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

B="$(cd "$(dirname "$0")/.." && pwd)"
R="$(cd "${B}/.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T:?}"' EXIT

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "${3}" "${2}"
}
fmt() { echo "$1" | grep -Eq '^20[0-9]{2}\.(0[1-9]|1[0-2])\.(0[1-9]|[12][0-9]|3[01])(\.[1-9][0-9]*)?$' && echo ok || echo bad; }
# as luci.adblock-lean reads it
webver() { sed -n 's/^ABL_VERSION="*\([^"]*\)"*$/\1/p' "$1" | head -n1; }

v="$(webver "${B}/adblock-lean")"
check "ABL_VERSION is a release date" "$(fmt "${v}")" ok
check "the update channel stays local-fork" "$(sed -n 's/^ABL_UPD_CHANNEL=//p' "${B}/adblock-lean")" local-fork
check "format: second release on a day" "$(fmt 2026.12.04.2)" ok
check "format: no dev string" "$(fmt dev-plus)" bad
check "format: no single digit day" "$(fmt 2026.12.4)" bad

# tools/release.sh on a copy: today's date, then .2 on the same day
mkdir -p "${T}/adblock-lean"
sed 's/^ABL_VERSION=.*/ABL_VERSION=2020.01.01/' "${B}/adblock-lean" > "${T}/adblock-lean/adblock-lean"
today="$(date +%Y.%m.%d)"
out="$(RELEASE_ROOT="${T}" RELEASE_NO_GIT=1 sh "${R}/tools/release.sh" 2>&1)"; rc=$?
check "release: exit code" "${rc}" 0
check "release: today's date" "$(webver "${T}/adblock-lean/adblock-lean")" "${today}"
RELEASE_ROOT="${T}" RELEASE_NO_GIT=1 sh "${R}/tools/release.sh" >/dev/null 2>&1
check "release: second one today gets .2" "$(webver "${T}/adblock-lean/adblock-lean")" "${today}.2"
RELEASE_ROOT="${T}" RELEASE_NO_GIT=1 sh "${R}/tools/release.sh" >/dev/null 2>&1
check "release: third one today gets .3" "$(webver "${T}/adblock-lean/adblock-lean")" "${today}.3"
check "release: only the version line changed" \
	"$(grep -v '^ABL_VERSION=' "${T}/adblock-lean/adblock-lean")" "$(grep -v '^ABL_VERSION=' "${B}/adblock-lean")"
check "release: one version line" "$(grep -c '^ABL_VERSION=' "${T}/adblock-lean/adblock-lean")" 1

# a clock behind the last release: refused, nothing changed
sed 's/^ABL_VERSION=.*/ABL_VERSION=2099.01.01/' "${B}/adblock-lean" > "${T}/adblock-lean/adblock-lean"
RELEASE_ROOT="${T}" RELEASE_NO_GIT=1 sh "${R}/tools/release.sh" >/dev/null 2>&1; rc=$?
check "release: clock behind the last release refused" "$([ "${rc}" != 0 ] && echo refused)" refused
check "release: clock behind: version kept" "$(webver "${T}/adblock-lean/adblock-lean")" 2099.01.01

[ "${fails}" = 0 ] && { echo "PASS ${n}/${n}"; exit 0; }
echo "FAIL ${fails}/${n}"; exit 1
