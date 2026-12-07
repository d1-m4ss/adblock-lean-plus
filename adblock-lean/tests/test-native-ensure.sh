#!/bin/sh
# While the package script changes DNS (its pid is in the mark), a start of the blocker does not put the filter back.
# usage: sh tests/test-native-ensure.sh   Prints one line per failed check and 'PASS n/n' or 'FAIL k/n'.
B="$(cd "$(dirname "$0")/../.." && pwd)"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T:?}"' EXIT
n=0 fails=0
check() { n=$((n+1)); [ "$2" = "$3" ] && return 0; fails=$((fails+1)); printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "$1" "$3" "$2"; }
awk '$0 == "native_dns_ensure()" { p = 1 } p { print } p && /^}/ { exit }' "$B/adblock-lean/usr/lib/adblock-lean/abl-native.sh" > "$T/e.sh"
. "$T/e.sh" || exit 1
e() { ( sh() { echo "$2" >> "$T/calls"; [ "$2" != apply ] || return 1; }; ABL_ENGINE_BIN=/bin/sh ABL_UNINSTALL_MARK="$T/mark"; : > "$T/calls"; native_dns_ensure; echo $(cat "$T/calls") ); }
echo $$ > "$T/mark"
check "while the package script runs: not applied" "$(e)" status
echo 999999 > "$T/mark"
check "a mark left behind does not block" "$(e)" "status apply"
rm -f "$T/mark"
check "no mark at all does not block" "$(e)" "status apply"
[ "$fails" = 0 ] && echo "PASS $n/$n" || echo "FAIL $fails/$n"
[ "$fails" = 0 ]
