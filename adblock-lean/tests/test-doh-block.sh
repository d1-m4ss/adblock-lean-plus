#!/bin/sh
# Tests the DoH/DoT blocking switch (abl-doh-block.sh): what it adds, what it removes, and that it touches nothing
# else. Runs on OpenWrt (a router or the rootfs container) with the real uci, on a firewall config and a blockset
# config in its own temporary directory; the service, the firewall reload and the checks are stubs.
# usage: sh tests/test-doh-block.sh
# Prints one line per failed check and 'PASS n/n' or 'FAIL k/n' at the end; exit code 0 only on PASS.

B="$(cd "$(dirname "$0")/.." && pwd)"
S="${B}/usr/lib/adblock-lean/abl-doh-block.sh"
T="$(mktemp -d)" || exit 1
trap 'rm -rf "${T:?}"' EXIT

n=0 fails=0
check() {
	n=$((n+1))
	[ "${2}" = "${3}" ] && return 0
	fails=$((fails+1))
	printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "${1}" "$(printf %s "${3}" | tr '\n' ' ')" "$(printf %s "${2}" | tr '\n' ' ')"
}
has() { case "${2}" in *"${3}"*) check "${1}" yes yes ;; *) check "${1}" "${2}" "...${3}..." ;; esac; }

cat > "${T}/service" <<-EOF
	#!/bin/sh
	echo "\$1" >> "${T}/service.calls"
	[ ! -f "${T}/pid/adblock-lean.pid" ] || echo "locked-at-start" >> "${T}/lock.log"
	[ ! -f "${T}/service.rewrite" ] || { rm -f "${T}/service.rewrite"; echo '# rewritten by adblock-lean' >> "${T}/cfg/blockset-01.conf"; }
	[ ! -f "${T}/service.useradds" ] || { rm -f "${T}/service.useradds"; sed -i 's/^\\(raw_block_lists="[^"]*\\)"/\\1 hagezi:fake"/' "${T}/cfg/blockset-01.conf"; }
	[ ! -f "${T}/service.kill2" ] || [ "\$(grep -c . "${T}/service.calls")" != 2 ] || { rm -f "${T}/service.kill2"; kill -TERM \$PPID; exit 0; }
	[ ! -f "${T}/service.stop" ] || { rm -f "${T}/service.stop"; : > "${T}/stopped"; exit 1; }
	[ ! -f "${T}/service.kill" ] || { rm -f "${T}/service.kill"; kill -TERM \$PPID; exit 0; }
	[ ! -f "${T}/service.fail" ] || { rm -f "${T}/service.fail"; exit 1; }
	# what a real run records in list-status; one run can be told to restore the old set or to skip our list
	now=\$(date +%s) good=1 state=ok
	[ ! -f "${T}/service.restored" ] || { rm -f "${T}/service.restored"; good=0; }
	[ ! -f "${T}/service.skipped" ] || { rm -f "${T}/service.skipped"; state=fail; }
	printf 'run %s %s\nlist %s %s %s 100 - hagezi:doh\n' "\$now" "\$good" "\$state" "\$now" "\$now" > "${T}/cfg/list-status"
	[ ! -f "${T}/service.otherfail" ] || { rm -f "${T}/service.otherfail"; echo "list fail \$now 0 0 net hagezi:pro" >> "${T}/cfg/list-status"; }
EOF
chmod 755 "${T}/service"

export ABL_CFG_DIR="${T}/cfg" ABL_SERVICE="${T}/service" ABL_PID_DIR="${T}/pid" \
	DOH_UCI="uci -c ${T}/uci -t ${T}/save" DOH_FW_RELOAD=true DOH_FW_CHECK=true DOH_DNS_CHECK=true DOH_ACTIVE_CHECK=true DOH_UPSTREAM_CHECK=true DOH_SETTLE=true
CFG="${T}/cfg/blockset-01.conf" SUBS="${T}/cfg/luci-subscriptions" MARK="${T}/cfg/doh-block"
U() { ${DOH_UCI} "$@"; }

reset() { # 1: value of raw_block_lists
	rm -rf "${T}/cfg" "${T}/uci" "${T}/save" "${T}/pid" "${T}/service.calls" "${T}/service.fail" "${T}/service.restored" "${T}/service.skipped" "${T}/service.rewrite" "${T}/lock.log" "${T}/service.kill" "${T}/service.useradds" "${T}/service.otherfail" "${T}/service.stop" "${T}/stopped" "${T}/service.kill2" "${T}/awk.count"
	mkdir -p "${T}/cfg" "${T}/uci" "${T}/save" "${T}/pid"
	printf '# comment\nwhitelist_mode="0"\nraw_block_lists="%s"\nraw_allow_lists=""\nadguard_block_lists="%s"\nhosts_block_lists=""\n' "${1-hagezi:pro hagezi:tif}" "${2-}" > "${CFG}"
	cat > "${T}/uci/firewall" <<-EOF
		config zone
			option name 'lan'
			list network 'lan'

		config zone
			option name 'wan'
			list network 'wan'

		config rule
			option name 'Allow-Ping'
			option src 'wan'
			option proto 'icmp'
			option target 'ACCEPT'
	EOF
}
snap() { cat "${CFG}"; U show firewall; cat "${SUBS}" 2>/dev/null; }
lists() { sed -n 's/^raw_block_lists="\(.*\)"$/\1/p' "${CFG}"; }
rule() { U show firewall.abl_doh_block 2>/dev/null | sort; }
run() { out="$(sh "${S}" "$@" 2>&1)"; rc=$?; }
calls() { cat "${T}/service.calls" 2>/dev/null | tr '\n' ' '; }

# clean system: on, on again, off
reset; before="$(snap)"
run status
check "status on a clean system" "${out}" "state=off
list=none
rule=none"
run on
check "on: exit code" "${rc}" 0
check "on: the list is appended" "$(lists)" "hagezi:pro hagezi:tif hagezi:doh"
check "on: exactly our rule" "$(rule)" "firewall.abl_doh_block.dest='*'
firewall.abl_doh_block.dest_port='853'
firewall.abl_doh_block.name='Adblock-lean-plus-Block-DoT-DoQ'
firewall.abl_doh_block.proto='tcp udp'
firewall.abl_doh_block.src='lan'
firewall.abl_doh_block.target='REJECT'
firewall.abl_doh_block=rule"
check "on: nothing else changed in the firewall" "$(U show firewall | grep -v '^firewall\.abl_doh_block')" "$(printf '%s\n' "${before}" | grep '^firewall\.')"
check "on: the other config lines are untouched" "$(grep -v '^raw_block_lists' "${CFG}")" "$(printf '%s\n' "${before}" | grep -v -e '^raw_block_lists' -e '^firewall\.')"
check "on: lists are updated once" "$(calls)" "start "
run status
check "status after on" "${out}" "state=on
list=added
rule=added
list_loaded=yes"
after="$(snap)"; run on
check "on again: nothing changes" "$(snap)" "${after}"
check "on again: no second update" "$(calls)" "start "
run off
check "off: exit code" "${rc}" 0
check "off: everything is as before" "$(snap)" "${before}"
check "off: the marker is gone" "$([ -f "${MARK}" ] && echo file)" ""
check "off: lists are updated" "$(calls)" "start start "

# off without a preceding on removes nothing, even if the user has the same settings
reset "hagezi:pro hagezi:doh"
U set firewall.abl_doh_block=rule; U set firewall.abl_doh_block.src=lan; U set firewall.abl_doh_block.dest_port=853
U set firewall.abl_doh_block.target=REJECT; U commit firewall; before="$(snap)"
run off
check "off without on: nothing removed" "$(snap)" "${before}"
check "off without on: no update" "$(calls)" ""

# the user already has the list: only the rule is ours
reset "hagezi:doh hagezi:pro"; before="$(snap)"
run on; check "own list: not added twice" "$(lists)" "hagezi:doh hagezi:pro"
run status; has "own list: reported as yours" "${out}" "list=yours"
run off; check "own list: kept by off" "$(snap)" "${before}"

# the full bypass list covers the DoH list
reset "hagezi:doh-vpn-proxy-bypass"
run on; check "full list present: nothing appended" "$(lists)" "hagezi:doh-vpn-proxy-bypass"

# the user already blocks port 853 from lan: no second rule, and theirs survives off
reset
U add firewall rule >/dev/null; U set 'firewall.@rule[-1].name=mine'; U set 'firewall.@rule[-1].src=lan'
U set 'firewall.@rule[-1].dest=wan'; U set 'firewall.@rule[-1].dest_port=853'; U set 'firewall.@rule[-1].target=REJECT'
U commit firewall; before="$(snap)"
run on; check "own rule: none added" "$(rule)" ""
check "own rule: the list is added" "$(lists)" "hagezi:pro hagezi:tif hagezi:doh"
run off; check "own rule: kept by off" "$(snap)" "${before}"

# a rule for one device only is not the same thing
reset
U add firewall rule >/dev/null; U set 'firewall.@rule[-1].src=lan'; U set 'firewall.@rule[-1].src_ip=192.168.1.5'
U set 'firewall.@rule[-1].dest_port=853'; U set 'firewall.@rule[-1].target=REJECT'; U commit firewall
run on; has "narrow rule: ours is still added" "$(rule)" "dest_port='853'"

# our rule edited by the user afterwards is kept
reset; run on
U set firewall.abl_doh_block.src_ip=192.168.1.7; U commit firewall; edited="$(rule)"
run off
check "edited rule: kept" "$(rule)" "${edited}"
check "edited rule: the list is removed" "$(lists)" "hagezi:pro hagezi:tif"
has "edited rule: the user is told" "${out}" "changed"

# list added by us and then removed by hand: off removes the rule only and succeeds
reset; before="$(snap)"; run on
sed -i 's/ hagezi:doh"/"/' "${CFG}"; run status; has "partial state is reported" "${out}" "state=partial"
run off; check "partial: off succeeds" "${rc}" 0
check "partial: back to the start" "$(snap)" "${before}"

# somebody's uncommitted firewall changes: refuse
reset; U set firewall.@zone[0].forward=ACCEPT; before="$(snap)"
run on
check "pending changes: refused" "$([ "${rc}" != 0 ] && echo refused)" refused
check "pending changes: nothing touched" "$(snap)" "${before}"

# a section with our name that we did not create
reset; U set firewall.abl_doh_block=rule; U set firewall.abl_doh_block.target=ACCEPT; U commit firewall; before="$(snap)"
run on
check "foreign section with our name: refused" "$([ "${rc}" != 0 ] && echo refused)" refused
check "foreign section with our name: untouched" "$(snap)" "${before}"

# adblock-lean busy
reset; before="$(snap)"; echo "$$" > "${T}/pid/adblock-lean.pid"
run on
check "busy: refused" "$([ "${rc}" != 0 ] && echo refused)" refused
check "busy: nothing touched" "$(snap)" "${before}"

# the list update fails: everything is put back
reset; before="$(snap)"; : > "${T}/service.fail"
run on
check "failed update: exit code" "$([ "${rc}" != 0 ] && echo failed)" failed
check "failed update: everything put back" "$(snap)" "${before}"
check "failed update: not marked as on" "$([ -f "${MARK}" ] && echo file)" ""
check "failed update: lists rebuilt after putting back" "$(calls)" "start start "

# the checks after the change fail: put back
reset; before="$(snap)"; DOH_DNS_CHECK=false; run on; DOH_DNS_CHECK=true
check "failed check: everything put back" "$(snap)" "${before}"

# adblock-lean not filtering (stopped or paused by the user): settings only, no update
reset; DOH_ACTIVE_CHECK=false; run on; DOH_ACTIVE_CHECK=true
check "inactive: no update started" "$(calls)" ""
check "inactive: the list is set" "$(lists)" "hagezi:pro hagezi:tif hagezi:doh"

# the web interface's subscription file: our line goes, a line the user had stays
reset; printf '1 raw hagezi:pro\n' > "${SUBS}"; run on
printf '1 raw hagezi:doh\n' >> "${SUBS}"; run off
check "subscriptions: the line added after on is removed" "$(cat "${SUBS}")" "1 raw hagezi:pro"
reset; printf '1 raw hagezi:pro\n0 raw hagezi:doh my name\n' > "${SUBS}"; run on; run off
check "subscriptions: the user's own line stays" "$(cat "${SUBS}")" "1 raw hagezi:pro
0 raw hagezi:doh my name"

# our list could not be downloaded (a set without it was installed, or every HaGeZi list failed and the old set was
# kept): the rule alone already blocks DoT, so the switch stays on with the list in the settings, retried later
for how in skipped "skipped restored"; do
	reset; for f in ${how}; do : > "${T}/service.${f}"; done; run on
	check "list not downloaded (${how}): on succeeds" "${rc}" 0
	check "list not downloaded (${how}): the list stays in the settings" "$(lists)" "hagezi:pro hagezi:tif hagezi:doh"
	has "list not downloaded (${how}): our rule is there" "$(rule)" "dest_port='853'"
	check "list not downloaded (${how}): one update, no rebuild" "$(calls)" "start "
	has "list not downloaded (${how}): the user is warned" "${out}" "WARNING: could not download the list hagezi:doh"
	has "list not downloaded (${how}): told that port 853 is blocked" "${out}" "port 853 is blocked"
	run status
	# a set without the list was installed: no; the old set was kept: unknown (it may have the list from before)
	exp=no; case "${how}" in *restored*) exp=unknown ;; esac
	check "list not downloaded (${how}): status" "${out}" "state=on
list=added
rule=added
list_loaded=${exp}"
	# the next update that gets it: loaded
	"${T}/service" start
	run status; has "list not downloaded (${how}): loaded after a later update" "${out}" "list_loaded=yes"
	run off; check "list not downloaded (${how}): off works" "${rc}" 0
done
# the list downloaded but the run kept the old set anyway (another reason, maybe our list): put back, as before
reset; before="$(snap)"; : > "${T}/service.restored"; run on
check "old set kept, list downloaded: reported as failed" "$([ "${rc}" != 0 ] && echo failed)" failed
check "old set kept, list downloaded: settings put back" "$(snap)" "${before}"
# later updates: a failed download is 'no'; a run that kept the old set says nothing about our list: 'unknown'
reset; run on; : > "${T}/service.skipped"; "${T}/service" start
run status; has "nightly download failed: reported" "${out}" "list_loaded=no"
reset; run on; : > "${T}/service.restored"; "${T}/service" start
run status; has "nightly run kept the old set: unknown" "${out}" "list_loaded=unknown"
# blockset_part_failed_action=STOP: our download failed and the run wrote no run line (the old good one stays)
reset; run on; sleep 1; t1=$(date +%s); printf 'run 1 1\nlist fail %s 0 0 net hagezi:doh\n' "${t1}" > "${T}/cfg/list-status"
run status; has "STOP run without a run line, set from before on: no" "${out}" "list_loaded=no"
reset; run on; "${T}/service" start; sleep 1; t1=$(date +%s)
printf 'run %s 1\nlist fail %s 0 0 net hagezi:doh\n' "$((t1 - 1))" "${t1}" > "${T}/cfg/list-status"
run status; has "STOP run without a run line, set from after on: unknown" "${out}" "list_loaded=unknown"
# no update since 'on' (adblock-lean not filtering): pending; a list-status line from before 'on' does not count
reset; printf 'run 1 1\nlist ok 1 1 100 - hagezi:doh\n' > "${T}/cfg/list-status"; DOH_ACTIVE_CHECK=false; run on; DOH_ACTIVE_CHECK=true
run status; has "no update since on: pending" "${out}" "list_loaded=pending"
# the list is the user's own: no list_loaded line (it may be there under another name)
reset "hagezi:doh hagezi:pro"; run on; run status
check "own list: no list_loaded line" "$(printf '%s\n' "${out}" | grep -c list_loaded)" 0

# switching off does not depend on a working download: settings go back, the user is told about the old list
for how in restored fail; do
	reset; before="$(snap)"; run on; : > "${T}/service.${how}"; run off
	check "off, update ${how}: exit code" "${rc}" 0
	check "off, update ${how}: settings are as before" "$(snap)" "${before}"
	has "off, update ${how}: the user is warned" "${out}" "WARNING"
done

# the engine rewrites its config during the update (fix-up after a version change): not our business
reset; : > "${T}/service.rewrite"; run on
check "config rewritten during the update: on succeeds" "${rc}" 0
check "config rewritten: the engine's change stays" "$(grep -c 'rewritten by' "${CFG}")" 1
reset; : > "${T}/service.rewrite"; : > "${T}/service.fail"; run on
check "rewritten and failed: our list taken out again" "$(lists)" "hagezi:pro hagezi:tif"
check "rewritten and failed: the engine's change stays" "$(grep -c 'rewritten by' "${CFG}")" 1

# the nightly update cannot read half-changed settings: adblock-lean's lock is held while they change,
# and free again when the update is started
reset
printf '#!/bin/sh\n[ ! -f "%s" ] || echo held >> "%s"\n' "${T}/pid/adblock-lean.pid" "${T}/lock.log" > "${T}/fwreload"
chmod 755 "${T}/fwreload"; DOH_FW_RELOAD="${T}/fwreload"; run on; DOH_FW_RELOAD=true
check "lock held while changing, free at start" "$(cat "${T}/lock.log" 2>/dev/null)" held
check "lock released afterwards" "$([ -f "${T}/pid/adblock-lean.pid" ] && echo left)" ""

# the same list under another name is recognised as the user's
H=https://raw.githubusercontent.com/hagezi/dns-blocklists/main
for src in "${H}/wildcard/doh-onlydomains.txt" "${H}/wildcard/doh-vpn-proxy-bypass-onlydomains.txt" HaGeZi:DoH \
	https://gitlab.com/hagezi/mirror/-/raw/main/dns-blocklists/wildcard/doh-onlydomains.txt \
	https://cdn.jsdelivr.net/gh/hagezi/dns-blocklists@latest/dnsmasq/doh.txt; do
	reset "${src}"; run on; check "same list as ${src##*/}: not added again" "$(lists)" "${src}"
	run status; has "same list as ${src##*/}: yours" "${out}" "list=yours"
done
for src in "${H}/adblock/doh.txt" https://adguardteam.github.io/HostlistsRegistry/assets/filter_52.txt; do
	reset hagezi:pro "${src}"; run on; check "in the AdGuard lists (${src##*/}): not added" "$(lists)" hagezi:pro
done
for src in https://lists.invalid/doh.txt "${H}/ips/doh.txt" "${H}/wildcard/pro-onlydomains.txt"; do
	reset "${src}"; run on; check "another list (${src##*/}): ours is added" "$(lists)" "${src} hagezi:doh"
done

# a check fails while the settings are still being changed: put back at once, no list download for it
for dir in on off; do
	reset; [ "${dir}" = off ] && run on; before="$(snap)"; ran="$(calls)"; t0=$(date +%s)
	DOH_FW_CHECK=false; run "${dir}"; DOH_FW_CHECK=true
	check "early failure (${dir}): reported" "$([ "${rc}" != 0 ] && echo failed)" failed
	check "early failure (${dir}): put back" "$(snap)" "${before}"
	check "early failure (${dir}): at once" "$([ $(( $(date +%s) - t0 )) -lt 10 ] && echo yes)" yes
	check "early failure (${dir}): no false busy warning" "$(printf '%s' "${out}" | grep -c 'still busy')" 0
	check "early failure (${dir}): no list update" "$(calls)" "${ran}"
done

# stopped in the middle (TERM): the settings are put back, nothing is downloaded again
reset; before="$(snap)"; : > "${T}/service.kill"; run on
check "TERM during on: not reported as success" "$([ "${rc}" != 0 ] && echo failed)" failed
check "TERM during on: put back" "$(snap)" "${before}"
check "TERM during on: no further update" "$(calls)" "start "
reset; run on; after="$(snap)"; : > "${T}/service.kill"; run off
check "TERM during off: still on, as before" "$(snap)" "${after}"

# somebody takes adblock-lean's lock away while the settings change
reset; before="$(snap)"
printf '#!/bin/sh\nrm -f "%s"\n' "${T}/pid/adblock-lean.pid" > "${T}/fwsteal"; chmod 755 "${T}/fwsteal"
DOH_FW_RELOAD="${T}/fwsteal"; run on; DOH_FW_RELOAD=true
check "lock lost: reported as failed" "$([ "${rc}" != 0 ] && echo failed)" failed
check "lock lost: put back" "$(snap)" "${before}"

# putting back removes our list only: a list added meanwhile stays
reset; : > "${T}/service.useradds"; : > "${T}/service.fail"; run on
check "put back keeps a list added meanwhile" "$(lists)" "hagezi:pro hagezi:tif hagezi:fake"

# another list failed to download: switched on, but the user is told which list is missing
reset; : > "${T}/service.otherfail"; run on
check "another list failed: still switched on" "${rc}" 0
has "another list failed: named in a warning" "${out}" "WARNING: not downloaded"
has "another list failed: its name" "${out}" "hagezi:pro"

# the engine takes and clears its lock in two steps, so it can remove or overwrite ours right after we took it
stub() { printf '#!/bin/sh\n[ -f "%s" ] || exit 0\nrm -f "%s"\n%s\n' "${T}/once" "${T}/once" "$1" > "${T}/settle"; chmod 755 "${T}/settle"; : > "${T}/once"; DOH_SETTLE="${T}/settle"; }
reset; echo 999999 > "${T}/pid/adblock-lean.pid"
stub "rm -rf '${T}/pid'"; run on; DOH_SETTLE=true
check "stale lock cleared by the engine under our feet: lock taken again" "${rc}" 0
check "stale lock cleared: the settle step ran" "$([ -f "${T}/once" ] && echo not-run)" ""
reset; before="$(snap)"
stub "echo $$ > '${T}/pid/adblock-lean.pid'"; run on; DOH_SETTLE=true
check "the engine overwrote our lock: refused" "$([ "${rc}" != 0 ] && echo refused)" refused
check "the engine overwrote our lock: nothing touched" "$(snap)" "${before}"
check "the engine overwrote our lock: it keeps the lock" "$(cat "${T}/pid/adblock-lean.pid" 2>/dev/null)" "$$"

script() { printf '#!/bin/sh\n%s\n' "$2" > "${T}/$1"; chmod 755 "${T}/$1"; }

# a failing run whose settings were meanwhile restored by someone else: nothing is added twice
reset; printf '1 raw hagezi:pro\n' > "${SUBS}"; run on; echo '1 raw hagezi:doh' >> "${SUBS}"
script dns-fail "echo '1 raw hagezi:doh' >> '${SUBS}'; sed -i 's/^\\(raw_block_lists=\"[^\"]*\\)\"/\\1 hagezi:doh hagezi:fake\"/' '${CFG}'; exit 1"
DOH_DNS_CHECK="${T}/dns-fail"; run off; DOH_DNS_CHECK=true
check "put back: the subscription line is there once" "$(grep -c '^1 raw hagezi:doh$' "${SUBS}")" 1
check "put back: our list is there once" "$(lists)" "hagezi:pro hagezi:tif hagezi:doh hagezi:fake"

# TERM while the config is being rewritten: no temporary file stays behind
reset; mkdir -p "${T}/bin"
script bin/awk "case \"\$*\" in *val=*) [ ! -f '${T}/awk.kill' ] || { rm -f '${T}/awk.kill'; kill -TERM \$PPID; } ;; esac; exec $(command -v awk) \"\$@\""
before="$(snap)"; : > "${T}/awk.kill"; OLDPATH="${PATH}"; PATH="${T}/bin:${PATH}"; run on; PATH="${OLDPATH}"
check "TERM during a rewrite: no temporary file left" "$(ls "${T}/cfg" | grep -c '\.doh\.')" 0
check "TERM during a rewrite: put back" "$(snap)" "${before}"

# TERM after the blocklists were rebuilt: the user is told that the loaded set may not match the settings
reset; script dns-kill 'kill -TERM $PPID; exit 0'
DOH_DNS_CHECK="${T}/dns-kill"; run on; DOH_DNS_CHECK=true
has "TERM after the update: warned" "${out}" "WARNING: the blocklist was not rebuilt"
check "TERM after the update: nothing downloaded again" "$(calls)" "start "

# adblock-lean stopped while the switch updates it: it stays stopped
reset; before="$(snap)"; script active "[ ! -f '${T}/stopped' ]"; : > "${T}/service.stop"
DOH_ACTIVE_CHECK="${T}/active"; run on; DOH_ACTIVE_CHECK=true
check "stopped meanwhile: not started again" "$(calls)" "start "
check "stopped meanwhile: put back" "$(snap)" "${before}"
has "stopped meanwhile: the user is told" "${out}" "not filtering"

# TERM while a failed run is being put back: the settings are still restored, and a cut-off rebuild is reported
reset; before="$(snap)"; : > "${T}/service.kill2"; DOH_DNS_CHECK=false; run on; DOH_DNS_CHECK=true
check "TERM during the rebuild after a failure: put back" "$(snap)" "${before}"
has "TERM during the rebuild after a failure: warned" "${out}" "WARNING: the blocklist was not rebuilt"
reset; before="$(snap)"; mkdir -p "${T}/bin"
script bin/awk "case \"\$*\" in *val=*) echo x >> '${T}/awk.count'; [ \"\$(grep -c x '${T}/awk.count')\" != 2 ] || kill -TERM \$PPID ;; esac; exec $(command -v awk) \"\$@\""
OLDPATH="${PATH}"; PATH="${T}/bin:${PATH}"; DOH_DNS_CHECK=false; run on; DOH_DNS_CHECK=true; PATH="${OLDPATH}"
check "TERM while the list line is put back: restored anyway" "$(snap)" "${before}"

# a user rule that is disabled or covers one address family only does not count as blocking
for opt in "enabled=false" "enabled=off" "enabled=no" "family=ipv6" "device=eth0"; do
	reset
	U add firewall rule >/dev/null; U set 'firewall.@rule[-1].src=lan'; U set 'firewall.@rule[-1].dest=wan'
	U set 'firewall.@rule[-1].dest_port=853'; U set 'firewall.@rule[-1].target=REJECT'; U set "firewall.@rule[-1].${opt}"; U commit firewall
	run on; has "user rule with ${opt}: ours is still added" "$(rule)" "dest_port='853'"
done

# the real check for "is a blocklist loaded" still works after the lists were read (globbing not left off)
# (every 'set -f' must be inside a subshell function, so it must not stand on a line of its own)
check "no globbing switched off for the rest of the script" "$(grep -c '^[[:space:]]*set -f' "${S}")" 0

# without an internet connection 'off' still works: only what resolved before must resolve after
reset; run on; DOH_UPSTREAM_CHECK=false; export DOH_UPSTREAM_CHECK; DOH_DNS_CHECK=''; DOH_LOCAL_CHECK=true; export DOH_LOCAL_CHECK
run off; check "off while the internet is down" "${rc}" 0
DOH_DNS_CHECK=true DOH_UPSTREAM_CHECK=true; unset DOH_LOCAL_CHECK

# the Lists page shows the list the switch adds under a name, like the other ready-made lists
NAMES="${B}/../luci-app/luci-app-adblock-lean/htdocs/luci-static/resources/view/adblock-lean/names.js"
check "web: the list added by the switch has a name" "$(grep -c "^[[:space:]]*\[ _('[^']*DoH[^']*'), 'raw', 'hagezi:doh' \]" "${NAMES}")" 1

if [ "${fails}" = 0 ]; then echo "PASS ${n}/${n}"; else echo "FAIL ${fails}/${n}"; exit 1; fi
