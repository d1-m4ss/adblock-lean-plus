#!/bin/sh
# Switch "block encrypted DNS bypass" (adblock-lean-plus). On: adds the blocklist hagezi:doh (names of public
# DoH/DoT servers) and a firewall rule that rejects tcp/udp 853 forwarded from lan (DoT, DoQ). Off: removes
# exactly what 'on' added. What the user already had is noted as theirs and never removed.
# Not covered: DoH to a server the client reaches by IP address.
# usage: sh abl-doh-block.sh status|on|off

CFG_DIR="${ABL_CFG_DIR:-/etc/adblock-lean}"
SERVICE="${ABL_SERVICE:-/etc/init.d/adblock-lean}"
PID_DIR="${ABL_PID_DIR:-/tmp/abl-pid}"
UCI="${DOH_UCI:-uci}"
MARK="${CFG_DIR}/doh-block"
SUBS="${CFG_DIR}/luci-subscriptions"
LOCK="${PID_DIR}-doh.lock"
LIST=hagezi:doh
SUPERSET=hagezi:doh-vpn-proxy-bypass
SEC=firewall.abl_doh_block
RULE_NAME=Adblock-lean-plus-Block-DoT-DoQ

# state of this run, for put_back
CHANGING=0 UPDATED=0 REBUILDING=0 LOCK_WAIT=60 NEW_LISTS='' LIST_CHANGE=none

say() { echo "$*"; }
die() { echo "ERROR: $*"; exit 1; }
u() { ${UCI} "$@"; }

# checks after a change (replaceable for tests)
fw_check() { # present|absent
	local n
	n=$(nft list ruleset 2>/dev/null | grep -c "${RULE_NAME}")
	if [ "$1" = present ]; then [ "${n}" -gt 0 ]; else [ "${n}" = 0 ]; fi
}
retry() { # run "$@" until it succeeds, for about 20 s
	local i=0
	while [ "${i}" -lt 10 ]; do
		"$@" && return 0
		sleep 2; i=$((i+1))
	done
	return 1
}
local_check() { nslookup -type=a localhost 127.0.0.1 >/dev/null 2>&1; }
upstream_check() { nslookup openwrt.org 127.0.0.1 >/dev/null 2>&1; }
# dnsmasq answers; internet names must resolve only if they did before (switching off works while the line is down)
dns_check() {
	retry ${LOCAL_CHECK} || return 1
	[ "${UPSTREAM_BEFORE}" != 1 ] || retry ${UPSTREAM_CHECK}
}
# is a blocklist loaded into dnsmasq now (not stopped or paused)?
active_check() { ls /tmp/dnsmasq*.d/abl-* >/dev/null 2>&1; }
FW_CHECK="${DOH_FW_CHECK:-fw_check}" DNS_CHECK="${DOH_DNS_CHECK:-dns_check}" ACTIVE_CHECK="${DOH_ACTIVE_CHECK:-active_check}"
LOCAL_CHECK="${DOH_LOCAL_CHECK:-local_check}" UPSTREAM_CHECK="${DOH_UPSTREAM_CHECK:-upstream_check}"
FW_RELOAD="${DOH_FW_RELOAD:-/etc/init.d/firewall reload}"
SETTLE="${DOH_SETTLE:-sleep 1}"

# blockset config with the lowest id
blockset_cfg() {
	ls "${CFG_DIR}"/blockset-*.conf 2>/dev/null |
		sed -n 's|.*/blockset-\(.*\)\.conf$|\1 &|p' | sort -n | head -n1 | cut -d' ' -f2-
}
lists() { sed -n 's/^[[:space:]]*raw_block_lists="\([^"]*\)".*/\1/p' "${CFG}"; }
has_token() { # 1: token, 2..: words
	local t="$1" w
	shift
	for w; do [ "${w}" = "${t}" ] && return 0; done
	return 1
}
values() { sed -n "s/^[[:space:]]*$1=\"\([^\"]*\)\".*/\1/p" "${CFG}"; }
# is this list entry (lower case) HaGeZi's DoH list or the bypass list that contains it, under any of its names?
is_doh_source() {
	case "$1" in
		"${LIST}"|"${SUPERSET}") return 0 ;;
		*/hostlistsregistry/assets/filter_52.txt) return 0 ;; # the bypass list in AdGuard's registry
		*hagezi*)
			case "${1%%\?*}" in
				*/ips/*) ;;
				*/doh.txt|*/doh-onlydomains.txt|*/doh-vpn-proxy-bypass.txt|*/doh-vpn-proxy-bypass-onlydomains.txt) return 0 ;;
			esac ;;
	esac
	return 1
}
has_list() ( set -f
	for w in $(values raw_block_lists) $(values adguard_block_lists) $(values hosts_block_lists); do
		is_doh_source "$(printf '%s' "${w}" | tr 'A-Z' 'a-z')" && exit 0
	done
	exit 1
)

# rewrite the value of raw_block_lists, keeping everything else in the file
set_lists() {
	local tmp="${CFG}.doh.$$"
	cp -p "${CFG}" "${tmp}" &&
	awk -v val="$1" '/^[ \t]*raw_block_lists="[^"]*"/ { a = index($0, "\""); r = substr($0, a + 1)
		print substr($0, 1, a) val substr(r, index(r, "\"")); next } { print }' "${CFG}" > "${tmp}" &&
	mv "${tmp}" "${CFG}" || { rm -f "${tmp}"; return 1; }
}
lists_with() { local v; v="$(lists)"; echo "${v:+${v} }${LIST}"; }
list_in_line() ( set -f; has_token "${LIST}" $(lists) )
lists_without() ( set -f
	out=''
	for w in $(lists); do [ "${w}" = "${LIST}" ] || out="${out:+${out} }${w}"; done
	echo "${out}"
)

sections() { u show firewall | sed -n "s/^firewall\.\([^.=]*\)=$1\$/\1/p"; }
get() { u -q get "firewall.$1.$2"; }

has_lan_zone() {
	local s
	for s in $(sections zone); do [ "$(get "${s}" name)" = lan ] && return 0; done
	return 1
}

our_rule_text() {
	cat <<-EOF
	${SEC}=rule
	${SEC}.dest='*'
	${SEC}.dest_port='853'
	${SEC}.name='${RULE_NAME}'
	${SEC}.proto='tcp udp'
	${SEC}.src='lan'
	${SEC}.target='REJECT'
	EOF
}
rule_exists() { u -q get "${SEC}" >/dev/null; }
rule_is_ours() { [ "$(u show "${SEC}" 2>/dev/null | sort)" = "$(our_rule_text | sort)" ]; }

# a rule, not ours, that already rejects tcp and udp 853 for the whole lan towards the internet
user_rule() ( set -f
	for s in $(sections rule); do
		case "$(get "${s}" target)" in REJECT|DROP) ;; *) continue ;; esac
		case "$(get "${s}" enabled)" in 0|no|off|false|disabled) continue ;; esac
		case "$(get "${s}" family)" in ''|any) ;; *) continue ;; esac
		[ "$(get "${s}" src)" = lan ] || continue
		case "$(get "${s}" dest)" in wan|'*') ;; *) continue ;; esac
		has_token 853 $(get "${s}" dest_port) || continue
		p=" $(get "${s}" proto) "
		case "${p}" in
			'  '|*' all '*|*' * '*) ;;
			*' tcp '*) case "${p}" in *' udp '*) ;; *) continue ;; esac ;;
			*) continue ;;
		esac
		for o in src_ip src_mac src_port dest_ip src_device device direction ipset mark extra helper set_mark set_xmark \
			set_dscp set_helper icmp_type start_time stop_time weekdays monthdays start_date stop_date limit; do
			[ -z "$(get "${s}" "${o}")" ] || continue 2
		done
		return 0
	done
	return 1
)

mark_get() { sed -n "s/^$1=//p" "${MARK}" 2>/dev/null; }

# our list in the blocklist, from the last update since 'on': yes; no (its download failed and a set without it was
# installed); pending (no update since 'on'); unknown (the update kept the previous set, which may or may not have it)
list_loaded() {
	local since
	since="$(date -r "${MARK}" +%s 2>/dev/null)" || { echo pending; return; }
	awk -v l="${LIST}" -v s="${since}" '
		$1 == "run" { good = ($3 == 1); rt = $2 }
		$1 == "list" && $7 == l && $3 >= s { st = $2; at = $3 }
		# a run that installed nothing new (old set kept; with STOP no run line at all) leaves it unknown, unless the
		# set in use is from before 'on' (it can not have the list)
		END { print (st == "" ? "pending" : st == "fail" && rt < s ? "no" : !(good && rt >= at) ? "unknown" : \
			st == "fail" ? "no" : "yes") }' \
		"${CFG_DIR}/list-status" 2>/dev/null || echo pending
}
# did our list fail to download in the run started at $1?
list_failed() {
	awk -v l="${LIST}" -v t="$1" '$1 == "list" && $7 == l && $2 == "fail" && $3 >= t { f = 1 } END { exit !f }' \
		"${CFG_DIR}/list-status" 2>/dev/null
}

show_status() {
	local state=off list=none rule=none
	if [ -f "${MARK}" ]; then
		state=on
		if has_list; then list="$(mark_get list)"; else list=missing state=partial; fi
		if [ "$(mark_get rule)" = added ]; then
			if ! rule_exists; then rule=missing state=partial
			elif ! rule_is_ours; then rule=changed state=partial
			else rule=added; fi
		else
			if user_rule || { rule_exists && rule_is_ours; }; then rule=yours; else rule=missing state=partial; fi
		fi
	else
		has_list && list=yours
		{ user_rule || rule_exists; } && rule=yours
	fi
	say "state=${state}"
	say "list=${list}"
	say "rule=${rule}"
	[ "${list}" != added ] || say "list_loaded=$(list_loaded)"
}

busy() {
	local pid=''
	[ -f "${PID_DIR}/adblock-lean.pid" ] && read -r pid _ < "${PID_DIR}/adblock-lean.pid"
	[ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null
}

# adblock-lean's own lock: while we hold it, no update (cron) can start and read half-changed settings
lock_engine() { # 1: how many times to wait 2 s for a running update
	local i=0
	[ "$(cat "${PID_DIR}/adblock-lean.pid" 2>/dev/null)" != "$$" ] || return 0 # held already
	mkdir -p "${PID_DIR}" || return 1
	while :; do
		if ( set -C; echo $$ > "${PID_DIR}/adblock-lean.pid" ) 2>/dev/null; then
			# the engine takes and clears its lock in two steps: wait, then make sure ours is still there
			${SETTLE}
			if [ "$(cat "${PID_DIR}/adblock-lean.pid" 2>/dev/null)" = "$$" ]; then
				echo doh-switch > "${PID_DIR}/adblock-lean.action"
				return 0
			fi
			mkdir -p "${PID_DIR}" || return 1 # the engine's cleanup removes the directory
		fi
		[ "${i}" -lt "$(( ${1:-0} + 2 ))" ] || return 1
		if busy; then [ "${i}" -lt "${1:-0}" ] || return 1; sleep 2
		else rm -f "${PID_DIR}/adblock-lean.pid"; fi # left by a process that is gone
		i=$((i+1))
	done
}
unlock_engine() {
	[ "$(cat "${PID_DIR}/adblock-lean.pid" 2>/dev/null)" != "$$" ] ||
		rm -f "${PID_DIR}/adblock-lean.pid" "${PID_DIR}/adblock-lean.action"
}

# refuse while something else is changing the same settings
precheck() {
	[ "$(grep -c '^[[:space:]]*raw_block_lists="[^"]*"' "${CFG}")" = 1 ] ||
		die "${CFG} must have exactly one raw_block_lists=\"...\" line; nothing changed"
	! busy || die "adblock-lean is busy, try again when it has finished; nothing changed"
	u show firewall >/dev/null 2>&1 || die "can not read the firewall config; nothing changed"
	[ -z "$(u changes firewall)" ] ||
		die "the firewall config has unapplied changes (LuCI or 'uci changes firewall'); apply or revert them first; nothing changed"
}

# state before the change, to compare against and to put back
remember() {
	OLD_LISTS="$(lists)"
	OLD_CFG_REST="$(grep -v '^[[:space:]]*raw_block_lists=' "${CFG}")"
	OLD_FW_REST="$(u show firewall | grep -v "^${SEC}[.=]")"
	HAD_RULE=0; rule_exists && HAD_RULE=1
	SUBS_CHANGED=0
	UPSTREAM_BEFORE=0; ${UPSTREAM_CHECK} && UPSTREAM_BEFORE=1
	OLD_MARK=0; [ -f "${MARK}" ] && { cp -p "${MARK}" "${LOCK}/mark" && OLD_MARK=1; }
}

add_rule() {
	u set "${SEC}=rule" &&
	u set "${SEC}.name=${RULE_NAME}" &&
	u set "${SEC}.src=lan" &&
	u set "${SEC}.dest=*" &&
	u set "${SEC}.proto=tcp udp" &&
	u set "${SEC}.dest_port=853" &&
	u set "${SEC}.target=REJECT" &&
	u commit firewall
}
del_rule() { u delete "${SEC}" && u commit firewall; }

# Did the run started at $1 install a new set (not the old one from backup), and with our list if $2 is 1?
# 'service adblock-lean start' exits 0 also when it restored the backup or skipped a list that failed to download.
run_good() {
	awk -v t="$1" -v want="$2" -v l="${LIST}" '
		$1 == "run" && $2 >= t && $3 == 1 { run = 1 }
		$1 == "list" && $7 == l && $2 == "ok" && $3 >= t { got = 1 }
		END { exit !(run && (want != 1 || got)) }' "${CFG_DIR}/list-status" 2>/dev/null
}

# lists the run started at $1 could not download: adblock-lean installs the set without them and calls it a success
warn_failed() {
	local f
	f="$(awk -v t="$1" '$1 == "list" && $2 == "fail" && $3 >= t { printf "%s ", $7 }' "${CFG_DIR}/list-status" 2>/dev/null)"
	[ -z "${f}" ] || say "WARNING: not downloaded, missing from the blocklist until the next successful update: ${f}"
}

# returns 0: done (or adblock-lean is not filtering: no update), 1: failed (adblock-lean failed or stopped, or did not
# install the intended set), 2: only the download of our list failed (when it had to be in the set)
update_lists() { # 1: 1 if our list must be in the new set
	local try=0 i t0
	${ACTIVE_CHECK} || [ "${WAS_ACTIVE}" = 1 ] || { say "adblock-lean is not filtering now: the lists take effect at its next start"; return 0; }
	say "updating the blocklists (about a minute)"
	while [ "${try}" -lt 3 ]; do
		# the nightly update may have started meanwhile
		i=0; while busy && [ "${i}" -lt 60 ]; do sleep 2; i=$((i+1)); done
		t0="$(date +%s)"
		UPDATED=1
		if "${SERVICE}" start >/dev/null 2>&1; then
			warn_failed "${t0}"
			run_good "${t0}" "$1" && return 0
			[ "$1" != 1 ] || ! list_failed "${t0}" || return 2
			say "the update did not install a new blocklist with the intended lists"
			return 1
		fi
		if ! busy; then
			# stopped meanwhile (or left without a blocklist): do not start it again behind the user's back
			if [ "${WAS_ACTIVE}" = 1 ] && ! ${ACTIVE_CHECK}; then
				WAS_ACTIVE=0
				say "WARNING: adblock-lean is not filtering now (stopped, or the update failed): not started again ('Update lists now')"
			fi
			return 1
		fi
		try=$((try+1))
	done
	return 1
}

# undo: only our list, rule, subscription line and the marker; other changes made meanwhile stay
put_back() {
	local cur
	trap '' INT TERM HUP # putting the settings back is not interrupted
	CHANGING=0
	say "putting the previous settings back"
	lock_engine "${LOCK_WAIT}" || say "WARNING: adblock-lean is still busy; restoring anyway"
	cur="$(lists)"
	if [ "${cur}" != "${OLD_LISTS}" ]; then
		if [ "${cur}" = "${NEW_LISTS}" ]; then cur="${OLD_LISTS}"
		elif [ "${LIST_CHANGE}" = added ]; then cur="$(lists_without)"
		elif [ "${LIST_CHANGE}" = removed ] && ! list_in_line; then cur="$(lists_with)"
		fi
		set_lists "${cur}" || say "WARNING: could not restore ${CFG}"
	fi
	if [ "${SUBS_CHANGED}" = 1 ]; then
		if cmp -s "${SUBS}" "${LOCK}/subs.new"; then cp "${LOCK}/subs" "${SUBS}"
		elif ! awk -v s="${LIST}" '$2 == "raw" && $3 == s && NF == 3 { f = 1 } END { exit !f }' "${SUBS}"; then
			awk -v s="${LIST}" '$2 == "raw" && $3 == s && NF == 3' "${LOCK}/subs" >> "${SUBS}"
		fi
	fi
	if [ "${HAD_RULE}" = 0 ] && rule_exists; then del_rule; ${FW_RELOAD} >/dev/null 2>&1; fi
	if [ "${HAD_RULE}" = 1 ] && ! rule_exists; then add_rule; ${FW_RELOAD} >/dev/null 2>&1; fi
	if [ "${OLD_MARK}" = 1 ]; then cp -p "${LOCK}/mark" "${MARK}"; else rm -f "${MARK}"; fi
	unlock_engine
	# rebuild only if an update ran with the settings now taken back
	[ "${UPDATED}" = 1 ] || return 0
	trap interrupted INT TERM HUP
	REBUILDING=1
	update_lists 0 || say "WARNING: the list update failed too; check 'logread -e adblock-lean'"
	REBUILDING=0
}

# stopped from outside (also by 'service adblock-lean stop'): settings back, nothing downloaded
interrupted() {
	trap '' INT TERM HUP
	say "interrupted"
	local ran="${REBUILDING}"
	if [ "${CHANGING}" = 1 ]; then
		ran="${UPDATED}"
		LOCK_WAIT=2 UPDATED=0
		put_back
	fi
	[ "${ran}" = 0 ] || say "WARNING: the blocklist was not rebuilt: it may differ from the settings until the next update ('Update lists now')"
	exit 1
}

rule_state() { # present|absent|any
	case "$1" in
		present) rule_is_ours && ${FW_CHECK} present || { say "check failed: the firewall rule is not active"; return 1; } ;;
		absent) ! rule_exists && ${FW_CHECK} absent || { say "check failed: the firewall rule is still there"; return 1; } ;;
	esac
}

# right after our edit, before anything else runs: nothing but the intended change happened
verify_edit() { # 1: expected raw_block_lists, 2: present|absent|any (our rule)
	[ "$(cat "${PID_DIR}/adblock-lean.pid" 2>/dev/null)" = "$$" ] ||
		{ say "check failed: adblock-lean's lock was taken away while the settings changed"; return 1; }
	[ "$(lists)" = "$1" ] || { say "check failed: the list line is not as intended"; return 1; }
	[ "$(grep -v '^[[:space:]]*raw_block_lists=' "${CFG}")" = "${OLD_CFG_REST}" ] ||
		{ say "check failed: other lines of ${CFG} changed"; return 1; }
	[ "$(u show firewall | grep -v "^${SEC}[.=]")" = "${OLD_FW_REST}" ] ||
		{ say "check failed: other firewall settings changed"; return 1; }
	rule_state "$2"
}

# after the update: the intended settings are still there and the router works
verify_after() { # as verify_edit
	[ "$(lists)" = "$1" ] || { say "check failed: the list line is not as intended"; return 1; }
	rule_state "$2" || return 1
	${DNS_CHECK} || { say "check failed: the router does not resolve names"; return 1; }
}

switch_on() {
	local list=yours rule=yours had=0 new expect=any ul=0
	[ ! -f "${MARK}" ] || { say "already switched on"; show_status; return 0; }
	precheck
	has_lan_zone || die "no firewall zone 'lan'; nothing changed"
	lock_engine || die "adblock-lean is busy, try again when it has finished; nothing changed"
	has_list || list=added
	if rule_exists; then
		rule_is_ours || die "a firewall section '${SEC#firewall.}' exists and is not the one this switch makes; nothing changed"
	else
		user_rule || rule=added
	fi
	[ -f "${SUBS}" ] && awk -v s="${LIST}" '$2 == "raw" && $3 == s { f = 1 } END { exit !f }' "${SUBS}" && had=1
	remember
	new="${OLD_LISTS}"; [ "${list}" = added ] && new="$(lists_with)"
	[ "${rule}" = added ] && expect=present
	NEW_LISTS="${new}"; [ "${list}" = added ] && LIST_CHANGE=added
	CHANGING=1
	# noted first, so that 'off' can undo an interrupted run
	printf 'list=%s\nrule=%s\nsubs_had=%s\n' "${list}" "${rule}" "${had}" > "${MARK}" || die "can not write ${MARK}; nothing changed"
	if [ "${list}" = added ]; then set_lists "${new}" || { put_back; die "could not write ${CFG}"; }; say "added the list ${LIST}"
	else say "the list is already in your settings: left as it is"; fi
	if [ "${rule}" = added ]; then add_rule && ${FW_RELOAD} >/dev/null 2>&1 || { put_back; die "could not add the firewall rule"; }
		say "added the firewall rule ${RULE_NAME}"
	else say "port 853 is already blocked by your own firewall rule: none added"; fi
	verify_edit "${new}" "${expect}" || { put_back; die "nothing is switched on"; }
	unlock_engine
	if [ "${list}" = added ]; then
		update_lists 1; ul=$?
		[ "${ul}" != 1 ] || { put_back; die "the list update failed; nothing is switched on"; }
	fi
	verify_after "${new}" "${expect}" || { put_back; die "nothing is switched on"; }
	CHANGING=0
	say "switched on"
	# the list could not be downloaded: kept in the settings, adblock-lean takes it in at its next good update
	[ "${ul}" != 2 ] || say "WARNING: could not download the list ${LIST}: port 853 is blocked; the list stays in the settings and is taken in by the next successful update ('Update lists now')"
}

switch_off() {
	local new del=0 expect=any stale=0
	[ -f "${MARK}" ] || { say "not switched on by this switch: nothing removed"; show_status; return 0; }
	precheck
	lock_engine || die "adblock-lean is busy, try again when it has finished; nothing changed"
	remember
	new="${OLD_LISTS}"; [ "$(mark_get list)" = added ] && new="$(lists_without)"
	if [ "$(mark_get rule)" = added ] && rule_exists; then
		if rule_is_ours; then del=1 expect=absent
		else say "the firewall rule '${SEC#firewall.}' was changed after it was added: kept, remove it yourself if you want"; fi
	fi
	NEW_LISTS="${new}"; [ "${new}" = "${OLD_LISTS}" ] || LIST_CHANGE=removed
	CHANGING=1
	if [ "$(mark_get list)" = added ] && [ "$(mark_get subs_had)" = 0 ] && [ -f "${SUBS}" ]; then
		cp -p "${SUBS}" "${LOCK}/subs" && cp -p "${SUBS}" "${LOCK}/subs.new" || die "can not back up ${SUBS}; nothing changed"
		SUBS_CHANGED=1
		awk -v s="${LIST}" '!($2 == "raw" && $3 == s && NF == 3)' "${SUBS}" > "${LOCK}/subs.new" &&
			cp "${LOCK}/subs.new" "${SUBS}" || { put_back; die "could not write ${SUBS}"; }
	fi
	if [ "${new}" != "${OLD_LISTS}" ]; then set_lists "${new}" || { put_back; die "could not write ${CFG}"; }; say "removed the list ${LIST}"; fi
	if [ "${del}" = 1 ]; then del_rule && ${FW_RELOAD} >/dev/null 2>&1 || { put_back; die "could not remove the firewall rule"; }
		say "removed the firewall rule ${RULE_NAME}"; fi
	rm -f "${MARK}"
	verify_edit "${new}" "${expect}" || { put_back; die "still switched on"; }
	unlock_engine
	# a failed download must not keep the user locked in: the settings stay off, the old set is replaced later
	[ "${new}" = "${OLD_LISTS}" ] || update_lists 0 || stale=1
	verify_after "${new}" "${expect}" || { put_back; die "still switched on"; }
	CHANGING=0
	say "switched off"
	[ "${stale}" = 0 ] || say "WARNING: the blocklist could not be rebuilt now, so the names from ${LIST} stay blocked until the next successful update ('Update lists now')"
}

CFG="$(blockset_cfg)"
[ -n "${CFG}" ] && [ -f "${CFG}" ] || die "no blockset config in ${CFG_DIR}"

case "$1" in
	status) show_status ;;
	on|off)
		mkdir "${LOCK}" 2>/dev/null || {
			# a lock left by an interrupted run (its process is gone) is taken over
			pid="$(cat "${LOCK}/pid" 2>/dev/null)"
			[ -n "${pid}" ] || { sleep 2; pid="$(cat "${LOCK}/pid" 2>/dev/null)"; } # just taken: pid not written yet
			[ -z "${pid}" ] || ! kill -0 "${pid}" 2>/dev/null || die "the switch is already running; nothing changed"
			rm -rf "${LOCK}"; mkdir "${LOCK}" || die "can not create ${LOCK}"
		}
		trap 'unlock_engine; rm -f "${CFG}.doh.$$"; rm -rf "${LOCK:?}"' EXIT
		trap interrupted INT TERM HUP
		echo $$ > "${LOCK}/pid"
		# a stopped list update must not leave adblock-lean looking inactive for the one that restores
		WAS_ACTIVE=0; ${ACTIVE_CHECK} && WAS_ACTIVE=1
		"switch_$1" ;;
	*) echo "usage: $0 status|on|off"; exit 1 ;;
esac
