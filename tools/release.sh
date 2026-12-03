#!/bin/sh
# Sets the version of adblock-lean-plus to today's date (YYYY.MM.DD; a further release on the same day: .2, .3, ...),
# commits it and tags it 'v<version>' in the local repository. Pushing stays a separate step:
#   git push origin main v<version>
# usage: sh tools/release.sh
# (tests: RELEASE_ROOT=<copy> RELEASE_NO_GIT=1 only rewrites <copy>/adblock-lean/adblock-lean)
cd "${RELEASE_ROOT:-$(dirname "$0")/..}" || exit 1
f=adblock-lean/adblock-lean
[ -f "${f}" ] || { echo "ERROR: ${f} not found"; exit 1; }
if [ -z "${RELEASE_NO_GIT}" ]; then
	[ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "ERROR: uncommitted changes; commit them first"; exit 1; }
fi
cur="$(sed -n 's/^ABL_VERSION="*\([^"]*\)"*$/\1/p' "${f}" | head -n1)"
day="$(date +%Y.%m.%d)"
case "${cur}" in
	"${day}") new="${day}.2" ;;
	"${day}".*) new="${day}.$(( ${cur##*.} + 1 ))" ;;
	*) new="${day}" ;;
esac
awk -v v="${new}" '!done && /^ABL_VERSION=/ { print "ABL_VERSION=" v; done = 1; next } { print }' "${f}" > "${f}.tmp" &&
	cat "${f}.tmp" > "${f}" && rm -f "${f}.tmp" || { echo "ERROR: could not write ${f}"; exit 1; }
echo "version ${cur} -> ${new}"
[ -z "${RELEASE_NO_GIT}" ] || exit 0
git commit -q -m "Release ${new}" -- "${f}" && git tag -a "v${new}" -m "adblock-lean-plus ${new}" &&
	echo "committed and tagged v${new}; publish with: git push origin main v${new}"
