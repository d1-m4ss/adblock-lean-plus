#!/bin/sh
# Sets the version of adblock-lean-plus to today's date (YYYY.MM.DD; a further release on the same day: .2, .3, ...),
# commits it and tags it 'v<version>' in the local repository. A version set by hand for today that has no tag yet
# is tagged as it is. Pushing stays a separate step: git push origin <branch> v<version>
# usage: sh tools/release.sh
# (tests: RELEASE_ROOT=<copy> RELEASE_NO_GIT=1 only rewrites <copy>/adblock-lean/adblock-lean)
cd "${RELEASE_ROOT:-$(dirname "$0")/..}" || exit 1
f=adblock-lean/adblock-lean
[ -f "${f}" ] || { echo "ERROR: ${f} not found"; exit 1; }
git=1; [ -z "${RELEASE_NO_GIT}" ] || git=0
if [ "${git}" = 1 ]; then
	[ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "ERROR: uncommitted changes; commit them first"; exit 1; }
	branch="$(git rev-parse --abbrev-ref HEAD)"
	[ "${branch}" = main ] || echo "NOTE: releasing from branch '${branch}', not main"
fi
has_tag() { [ "${git}" = 1 ] && git rev-parse -q --verify "refs/tags/v$1" >/dev/null; }

cur="$(sed -n 's/^ABL_VERSION="*\([^"]*\)"*$/\1/p' "${f}" | head -n1)"
day="$(date +%Y.%m.%d)"
cur_day="$(echo "${cur}" | cut -c1-10)"
case "${cur_day}" in
	[0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9])
		[ "$(printf '%s\n%s\n' "${cur_day}" "${day}" | sort | head -n1)" = "${cur_day}" ] ||
			{ echo "ERROR: today (${day}) is before the current version ${cur}: check the clock"; exit 1; } ;;
esac
case "${cur}" in
	"${day}"|"${day}".*)
		if [ "${git}" = 1 ] && ! has_tag "${cur}"; then new="${cur}"
		elif [ "${cur}" = "${day}" ]; then new="${day}.2"
		else new="${day}.$(( ${cur##*.} + 1 ))"; fi ;;
	*) new="${day}" ;;
esac
! has_tag "${new}" || { echo "ERROR: tag v${new} already exists"; exit 1; }

if [ "${new}" != "${cur}" ]; then
	awk -v v="${new}" '!done && /^ABL_VERSION=/ { print "ABL_VERSION=" v; done = 1; next } { print }' "${f}" > "${f}.tmp" &&
		cat "${f}.tmp" > "${f}" && rm -f "${f}.tmp" || { echo "ERROR: could not write ${f}"; exit 1; }
fi
echo "version ${cur} -> ${new}"
[ "${git}" = 1 ] || exit 0
if [ "${new}" != "${cur}" ]; then git commit -q -m "Release ${new}" -- "${f}" || exit 1; fi
git tag -a "v${new}" -m "adblock-lean-plus ${new}" || exit 1
echo "tagged v${new}; publish with: git push origin ${branch} v${new}"
