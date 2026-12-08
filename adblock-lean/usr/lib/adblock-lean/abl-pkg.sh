#!/bin/sh
# adblock-lean-plus: what the apk package does on the router, and the "Encrypted DNS" switch of the web page.
#   install    after 'apk add': settings (if there are none), the DNS filter, start at boot, first list download
#   upgrade    after 'apk upgrade': settings and the "start at boot" choice are kept
#   remove     before 'apk del': dnsmasq gets working DNS servers back, then the blocker is taken out
#   doh-on     https-dns-proxy (installed if needed) becomes dnsmasq's upstream
#   doh-off    dnsmasq goes back to its own servers, else to those of the internet connection
#   doh-status prints installed=0|1 and state=on|off
# SPDX-License-Identifier: GPL-2.0-only
set -u
# the web page runs this with rpcd's umask 077, but the filter runs as its own user and must read what is written here
umask 022
CFG=/etc/adblock-lean
SVC=/etc/init.d/adblock-lean
ENGINE_INIT=/etc/init.d/abl-engine
BIN=/usr/libexec/adblock-lean/abl-engine
UCI_SH=/usr/lib/adblock-lean/abl-native-uci.sh
DOH_INIT=/etc/init.d/https-dns-proxy
DOH_CFG=/etc/config/https-dns-proxy
DOH_TEMPLATE=/usr/share/adblock-lean/https-dns-proxy
DOH_MARK=$CFG/doh-added-by-installer
DOH_REPLACED=$CFG/doh-replaced.saved
DOH_LOCK=/tmp/abl-pid-encdns.lock
DHCP_BAK=/tmp/adblock-lean-plus-dhcp.bak
UCI_DELTA=/tmp/.uci/dhcp
UCI_HELD=/tmp/adblock-lean-plus-uci-dhcp.held
NTP_DNS='1.1.1.1 1.0.0.1'
NTP_MARK=$CFG/ntp-exceptions-added-by-installer
FALLBACK_DNS=1.1.1.1
# while this file holds our pid, a list update or WAN event does not put the filter back (native_dns_ensure)
BUSY_MARK=/var/run/abl-uninstalling
START_LOG=/tmp/abl-pkg-start.log

say() { printf '%s\n' "$*"; }
warn() { say "WARNING: $*"; logger -t adblock-lean-plus -p user.warn "$*" 2>/dev/null; }

instances() { uci -q -X show dhcp | sed -n 's/^dhcp\.\([A-Za-z0-9_]*\)=dnsmasq$/\1/p'; }
# the one dnsmasq instance this package supports, and its port
use_instance() {
	INSTANCE=$(instances)
	[ "$(printf '%s\n' "$INSTANCE" | grep -c .)" = 1 ] || return 1
	PORT=$(uci -q get "dhcp.$INSTANCE.port"); PORT=${PORT:-53}
}

resolves() { # port [name] [tries]
	_n=0
	while [ "$_n" -lt "${3:-10}" ]; do
		nslookup -type=a -timeout=2 -retry=1 -port="$1" "${2:-openwrt.org}" 127.0.0.1 >/dev/null 2>&1 && return 0
		sleep 1; _n=$((_n + 1))
	done
	return 1
}

restart_dnsmasq() { /etc/init.d/dnsmasq restart >/dev/null 2>&1; }

filter_applied() { [ "$(sh "$UCI_SH" status 2>/dev/null)" = applied ]; }

engine_answers() { "$BIN" ctl /var/run/abl-engine/ctl.sock status >/dev/null 2>&1; }

# waits until the process is gone, so that a later start is not mistaken for it
engine_stop() {
	"$ENGINE_INIT" stop >/dev/null 2>&1
	_n=0
	while [ "$_n" -lt 20 ] && engine_answers; do sleep 1; _n=$((_n + 1)); done
}

# the filter goes between dnsmasq and its upstream servers
filter_on() {
	filter_applied && return 0
	_why=$(sh "$UCI_SH" apply 2>&1) || { warn "DNS filter not set up, nothing is blocked: ${_why#abl-native-uci: }"; return 1; }
	engine_up
}

# (re)starts the filter and checks that names resolve through it; else dnsmasq goes back to its own servers
engine_up() {
	engine_stop
	"$ENGINE_INIT" enable >/dev/null 2>&1
	"$ENGINE_INIT" start >/dev/null 2>&1
	_n=0
	until engine_answers; do
		_n=$((_n + 1)); [ "$_n" -lt 20 ] || break; sleep 1
	done
	[ "$_n" -lt 20 ] && restart_dnsmasq && { [ "$PORT" = 0 ] || resolves "$PORT" openwrt.org 20; } && return 0
	warn "names did not resolve through the DNS filter: dnsmasq is back on its own servers (logread -e abl-engine)"
	sh "$UCI_SH" revert >/dev/null 2>&1
	restart_dnsmasq
	"$ENGINE_INIT" stop >/dev/null 2>&1
	return 1
}

filter_off() {
	[ -f "$CFG/uci-servers.saved" ] || return 0
	sh "$UCI_SH" revert 2>&1 | grep -qE 'reverted|not applied' || return 1
	restart_dnsmasq || return 1
	engine_stop
	return 0
}

# --- DoH ---------------------------------------------------------------------------------------------------------

doh_ports() {
	_f=$DOH_CFG; [ -f "$_f" ] || _f=$DOH_TEMPLATE
	sed -n "s/^[[:space:]]*option[[:space:]]*listen_port[[:space:]]*['\"]\{0,1\}\([0-9]*\).*/\1/p" "$_f"
}
doh_safe() {
	[ "$(uci -q get https-dns-proxy.config.dnsmasq_config_update)" = '-' ] &&
	[ "$(uci -q get https-dns-proxy.config.force_dns)" = 0 ]
}
is_proxy() {
	case "$1" in '127.0.0.1#'*) ;; *) return 1 ;; esac
	case " $(echo $(doh_ports)) " in *" ${1#*#} "*) return 0 ;; esac
	return 1
}
# dnsmasq's upstreams for all domains; behind the DNS filter, the ones saved from before it
upstreams() {
	_l=$(uci -q get "dhcp.$INSTANCE.server")
	case " $_l " in *' 127.0.0.1#5359 '*) [ -f "$CFG/uci-servers.saved" ] && _l=$(cat "$CFG/uci-servers.saved") ;; esac
	for _s in $_l; do
		case "$_s" in '/#/'*) say "$_s" ;; /*) ;; *) say "$_s" ;; esac
	done
}
doh_active() {
	_u=$(upstreams)
	[ -n "$_u" ] || return 1
	for _s in $_u; do is_proxy "$_s" || return 1; done
}

# NTP server names without a per-domain upstream: without one, a router whose clock is far off can not recover
# (DoH needs a correct time for its certificates, setting the time needs DNS)
ntp_missing() {
	_local=$(uci -q get "dhcp.$INSTANCE.domain")
	for _h in $(uci -q get system.ntp.server); do
		case "$_h" in *:*) continue ;; *[!0-9.]*) ;; *) continue ;; esac
		case "$_h" in
			pool.ntp.org|*.pool.ntp.org) _h=pool.ntp.org ;;
			*.lan|*.local|*.home.arpa) continue ;;
			*.*) ;;
			*) continue ;;
		esac
		[ -n "$_local" ] && case "$_h" in *".$_local") continue ;; esac
		_found=0
		for _s in $(uci -q get "dhcp.$INSTANCE.server"); do
			case "$_s" in /*"/$_h/"*|"/$_h/"*) _found=1 ;; esac
		done
		[ "$_found" = 1 ] || say "$_h"
	done | sort -u
}

restore_dhcp() {
	uci -q revert dhcp
	cp "$DHCP_BAK" /etc/config/dhcp && restart_dnsmasq
	say "previous DNS settings restored"
}

# dnsmasq forwards to the DoH proxies only; undone when names do not resolve. The filter must be off.
dns_to_proxies() {
	_ok=''
	for _pt in $(doh_ports); do resolves "$_pt" && _ok="$_ok $_pt"; done
	[ -n "$_ok" ] || { warn "no DoH proxy answers: DNS settings not changed (logread -e https-dns-proxy)"; return 1; }
	say "DoH proxies answering on ports:$_ok"
	cp /etc/config/dhcp "$DHCP_BAK" || return 1
	set -f
	_rv=0 _added=''
	_active=0; doh_active && _active=1
	_old=$(upstreams) _nr=$(uci -q get "dhcp.$INSTANCE.noresolv")
	for _s in $(upstreams); do uci del_list "dhcp.$INSTANCE.server=$_s" || _rv=1; done
	for _pt in $(doh_ports); do uci add_list "dhcp.$INSTANCE.server=127.0.0.1#$_pt" || _rv=1; done
	uci set "dhcp.$INSTANCE.noresolv=1" || _rv=1
	for _d in $(ntp_missing); do
		for _ip in $NTP_DNS; do uci add_list "dhcp.$INSTANCE.server=/$_d/$_ip" || _rv=1; done
		_added="$_added $_d"
	done
	[ "$_rv" = 0 ] && uci commit dhcp && restart_dnsmasq && { [ "$PORT" = 0 ] || resolves "$PORT" openwrt.org 20; } || _rv=1
	if [ "$_rv" != 0 ]; then
		warn "DNS does not work with the DoH proxies"
		restore_dhcp
		set +f
		return 1
	fi
	# the exceptions are only worth keeping if plain DNS gets through on this network
	_good='' _dropped=''
	for _d in $_added; do
		if [ "$PORT" = 0 ] || resolves "$PORT" "$_d" 5; then
			_good="$_good $_d"
		else
			for _ip in $NTP_DNS; do uci del_list "dhcp.$INSTANCE.server=/$_d/$_ip"; done
			warn "'$_d' does not resolve over plain DNS: exception not kept"
			_dropped=1
		fi
	done
	if [ -n "$_dropped" ]; then
		uci commit dhcp && restart_dnsmasq && { [ "$PORT" = 0 ] || resolves "$PORT" openwrt.org 20; } ||
			{ restore_dhcp; set +f; return 1; }
	fi
	for _d in $_good; do
		for _ip in $NTP_DNS; do echo "$INSTANCE /$_d/$_ip" >> "$NTP_MARK"; done
	done
	# the user's own servers that were replaced come back when the switch is turned off
	if [ "$_active" = 0 ]; then
		_own=''
		for _s in $_old; do is_proxy "$_s" || _own="$_own $_s"; done
		if [ -n "$_own" ]; then
			{ echo "noresolv=${_nr:--}"; printf '%s\n' $_own; } > "$DOH_REPLACED"
		else
			rm -f "$DOH_REPLACED"
		fi
	fi
	set +f
	rm -f "$DHCP_BAK"
}

# dnsmasq leaves the proxies: its other upstreams, else the internet connection's, else a public resolver.
# The filter must be off.
dns_from_proxies() {
	cp /etc/config/dhcp "$DHCP_BAK" || return 1
	set -f
	for _s in $(uci -q get "dhcp.$INSTANCE.server"); do
		if is_proxy "$_s"; then uci del_list "dhcp.$INSTANCE.server=$_s"; fi
	done
	# time server exceptions: only those noted as ours
	for _s in $(sed -n "s/^$INSTANCE //p" "$NTP_MARK" 2>/dev/null); do uci -q del_list "dhcp.$INSTANCE.server=$_s"; done
	if [ -f "$DOH_REPLACED" ]; then
		for _s in $(grep -v '^noresolv=' "$DOH_REPLACED"); do
			uci -q del_list "dhcp.$INSTANCE.server=$_s"
			uci add_list "dhcp.$INSTANCE.server=$_s"
		done
		_nr=$(sed -n 's/^noresolv=//p' "$DOH_REPLACED")
		if [ "$_nr" = - ]; then uci -q delete "dhcp.$INSTANCE.noresolv"; else uci set "dhcp.$INSTANCE.noresolv=$_nr"; fi
	else
		_plain=0
		for _s in $(uci -q get "dhcp.$INSTANCE.server"); do case "$_s" in /*) ;; *) _plain=1 ;; esac; done
		[ "$_plain" = 1 ] || uci -q delete "dhcp.$INSTANCE.noresolv"
	fi
	set +f
	uci commit dhcp && restart_dnsmasq || { restore_dhcp; return 1; }
	if [ "$PORT" != 0 ] && ! resolves "$PORT" openwrt.org 20; then
		warn "no DNS server from the internet connection: using $FALLBACK_DNS"
		uci add_list "dhcp.$INSTANCE.server=$FALLBACK_DNS" && uci commit dhcp && restart_dnsmasq &&
			resolves "$PORT" openwrt.org 20 || { restore_dhcp; return 1; }
	fi
	[ ! -f "$NTP_MARK" ] || sed -i "/^$INSTANCE /d" "$NTP_MARK"
	rm -f "$DHCP_BAK" "$DOH_REPLACED"
}

doh_lock() {
	if ! mkdir "$DOH_LOCK" 2>/dev/null; then
		_pid=$(cat "$DOH_LOCK/pid" 2>/dev/null)
		# just made by another run, which has not written its pid yet
		[ -n "$_pid" ] || { sleep 2; _pid=$(cat "$DOH_LOCK/pid" 2>/dev/null); }
		[ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && { say "ERROR: the switch is already running"; exit 1; }
		rm -rf "$DOH_LOCK"; mkdir "$DOH_LOCK" || exit 1
	fi
	echo $$ > "$DOH_LOCK/pid"
	echo $$ > "$BUSY_MARK"
	trap 'rm -rf "$DOH_LOCK"; rm -f "$BUSY_MARK"' EXIT
	# a lost page or session must not end the script between a change and its check
	trap '' HUP PIPE
}

doh_on() {
	use_instance || { say "ERROR: only one dnsmasq instance is supported"; return 1; }
	[ -z "$(uci -q changes dhcp)" ] || { say "ERROR: DHCP and DNS settings have unsaved changes: save or revert them first"; return 1; }
	if [ -x "$DOH_INIT" ] && ! doh_safe; then
		say "ERROR: https-dns-proxy is set to rewrite dnsmasq or the firewall (dnsmasq_config_update, force_dns)"
		return 1
	fi
	doh_lock
	_was=0; filter_applied && _was=1
	filter_off || { say "ERROR: could not take the DNS filter out"; return 1; }
	_rv=0
	if [ ! -x "$DOH_INIT" ]; then
		# our settings first, so that the package leaves dnsmasq and the firewall alone
		_new=0
		if [ ! -f "$DOH_CFG" ]; then cp "$DOH_TEMPLATE" "$DOH_CFG" && _new=1; fi
		doh_safe || { say "ERROR: $DOH_CFG lets https-dns-proxy rewrite dnsmasq or the firewall"; _rv=1; }
		if [ "$_rv" = 0 ]; then
			say "installing https-dns-proxy"
			if apk update </dev/null >/dev/null 2>&1; apk add https-dns-proxy </dev/null; then
				mkdir -p "$CFG" && : > "$DOH_MARK"
				[ "$_new" = 0 ] || rm -f "$DOH_CFG.apk-new"
			else
				say "ERROR: installing https-dns-proxy failed"; _rv=1
			fi
		fi
	fi
	if [ "$_rv" = 0 ]; then
		"$DOH_INIT" enabled 2>/dev/null || "$DOH_INIT" enable
		"$DOH_INIT" running >/dev/null 2>&1 || "$DOH_INIT" start >/dev/null 2>&1
		dns_to_proxies || _rv=1
	fi
	[ "$_was" = 0 ] || filter_on || _rv=1
	[ "$_rv" != 0 ] || say "encrypted DNS is on"
	return "$_rv"
}

doh_off() {
	use_instance || { say "ERROR: only one dnsmasq instance is supported"; return 1; }
	[ -z "$(uci -q changes dhcp)" ] || { say "ERROR: DHCP and DNS settings have unsaved changes: save or revert them first"; return 1; }
	doh_lock
	_was=0; filter_applied && _was=1
	filter_off || { say "ERROR: could not take the DNS filter out"; return 1; }
	_rv=0
	dns_from_proxies || _rv=1
	if [ "$_rv" = 0 ] && [ -f "$DOH_MARK" ]; then
		say "removing https-dns-proxy"
		if apk del https-dns-proxy </dev/null; then
			rm -f "$DOH_CFG" "$DOH_CFG.apk-new" "$DOH_MARK"
		else
			warn "could not remove https-dns-proxy"
		fi
	fi
	[ "$_was" = 0 ] || filter_on || _rv=1
	[ "$_rv" != 0 ] || say "encrypted DNS is off"
	return "$_rv"
}

doh_status() {
	if [ -x "$DOH_INIT" ]; then say installed=1; else say installed=0; fi
	if use_instance && [ -x "$DOH_INIT" ] && doh_active; then say state=on; else say state=off; fi
}

# --- package -----------------------------------------------------------------------------------------------------

# what the script versions of adblock-lean-plus left behind
cleanup_old() {
	if [ -e /etc/init.d/adblock-lean-doh-watch ]; then
		/etc/init.d/adblock-lean-doh-watch off >/dev/null 2>&1 &&
			rm -f /etc/init.d/adblock-lean-doh-watch "$CFG/doh-watch.sh" "$CFG/doh-fallback-servers"
	fi
	if [ -e /etc/init.d/adblock-lean-stats ]; then
		{ /etc/init.d/adblock-lean-stats disable; /etc/init.d/adblock-lean-stats stop; } >/dev/null 2>&1
		rm -f /etc/init.d/adblock-lean-stats
	fi
	! ls /tmp/dnsmasq*.d/adblock-lean-plus-stats.conf >/dev/null 2>&1 || { rm -f /tmp/dnsmasq*.d/adblock-lean-plus-stats.conf; restart_dnsmasq; }
	rm -rf /tmp/abl-stats /tmp/abl-stats.state /var/run/dnsmasq/abl-q.* /usr/lib/adblock-lean/abl-stats-parse.awk /usr/lib/adblock-lean/abl-native-switch.sh
	rm -f "$CFG"/boot-cs.* /usr/sbin/adblock-lean-plus-update /usr/sbin/adblock-lean-plus-uninstall
	[ ! -f "$CFG/global.conf" ] || sed -i '/^[[:space:]]*engine=/d;/^[[:space:]]*# Engine which applies the blocklists/d;/^[[:space:]]*# small DNS filter, /d' "$CFG/global.conf"
}

# the user the filter runs as (no shell, no home): its own uid, never one that exists
engine_user() {
	if id abl-engine >/dev/null 2>&1 && [ "$(id -u abl-engine)" = "$(id -u dnsmasq 2>/dev/null || echo x)" ]; then
		sed -i '/^abl-engine:/d' /etc/passwd /etc/group
	fi
	id abl-engine >/dev/null 2>&1 && return 0
	_uid=460
	while awk -F: -v u="$_uid" '$3 == u { f = 1 } END { exit !f }' /etc/passwd /etc/group; do _uid=$((_uid + 1)); done
	echo "abl-engine:x:$_uid:$_uid:abl-engine:/var/run/abl-engine:/bin/false" >> /etc/passwd
	echo "abl-engine:x:$_uid:" >> /etc/group
}

gen_cfg() { sh -c ". $SVC; detect_main_utils; . /usr/lib/adblock-lean/abl-lib.sh; print_def_cfg $*"; }

# global.conf and one blockset config, only when there are none. Preset: the highest one whose RAM the router has.
default_config() {
	if [ ! -f "$CFG/global.conf" ]; then
		gen_cfg global > "$CFG/global.conf.new" && [ -s "$CFG/global.conf.new" ] || return 1
		sed -i 's|^upd_schedule=.*|upd_schedule="0 5 * * *"|' "$CFG/global.conf.new"
		mv "$CFG/global.conf.new" "$CFG/global.conf"
	fi
	set -- "$CFG"/blockset-*.conf
	[ ! -f "$1" ] || return 0
	_confdir=$(sed -n 's/^conf-dir=\([^,]*\).*/\1/p' "/var/etc/dnsmasq.conf.$INSTANCE" 2>/dev/null | head -n1)
	[ -n "$_confdir" ] || _confdir=$(uci -q get "dhcp.$INSTANCE.confdir")
	[ -n "$_confdir" ] || { warn "can not find the conf-dir of dnsmasq (is it running?)"; return 1; }
	_mem=$(awk '/^MemTotal/ { print $2 }' /proc/meminfo)
	_preset=medium
	for _p in large:512 huge:1024; do
		[ "$_mem" -lt $(( ${_p#*:} * 800 )) ] || _preset=${_p%:*}
	done
	_b=$CFG/blockset-01.conf
	gen_cfg bl -i 01 -p "$_preset" -n "$INSTANCE" -c "$_confdir" > "$_b.new" && [ -s "$_b.new" ] || return 1
	mv "$_b.new" "$_b"
	say "blocklists: preset '$_preset'"
}

# the list download takes minutes and must not hold apk: in the background, once dnsmasq answers
start_later() {
	say "downloading the lists in the background (1-3 minutes): $START_LOG"
	( DO_DIALOGS=0 setsid "$SVC" start </dev/null >"$START_LOG" 2>&1 & )
}

# apk keeps a file under /etc that it did not put there (a script install, files kept over a firmware upgrade) and
# writes the package's one next to it. These are program files, not settings: the package's ones are the right ones.
take_new_files() {
	for _f in "$SVC" "$ENGINE_INIT" "$CFG/99-abl-hotplug.sh"; do
		[ ! -f "$_f.apk-new" ] || mv -f "$_f.apk-new" "$_f" || return 1
	done
}

setup() { # install|upgrade
	take_new_files || { warn "can not replace the old program files: not set up"; return 0; }
	# before the checks: without the register, adblock-lean refuses to run at all
	mkdir -p "$CFG" || return 1
	md5sum "$SVC" /usr/lib/adblock-lean/abl-lib.sh /usr/lib/adblock-lean/abl-process.sh /usr/lib/adblock-lean/abl-manage.sh \
		/usr/lib/adblock-lean/abl-scheduler.sh /usr/lib/adblock-lean/abl-native.sh > "$CFG/abl-reg.md5" || return 1
	# a script install moving to the package is an upgrade for its user, though apk calls it an install
	_mode=$1
	[ ! -e /usr/sbin/adblock-lean-plus-update ] || _mode=upgrade
	[ -z "$(uci -q changes dhcp)" ] || { warn "DHCP and DNS settings have unsaved changes: not set up. Then: sh /usr/lib/adblock-lean/abl-pkg.sh $1"; return 0; }
	use_instance || { warn "only one dnsmasq instance is supported: not set up"; return 0; }
	[ "$(uci -q get "dhcp.$INSTANCE.dnssec")" != 1 ] || { warn "dnsmasq option dnssec is not supported: not set up"; return 0; }
	[ "$(ls "$CFG"/blockset-*.conf 2>/dev/null | wc -l)" -le 1 ] || { warn "only one blockset is supported: not set up"; return 0; }

	cleanup_old
	engine_user
	default_config || { warn "could not write the settings: not set up"; return 0; }
	DO_DIALOGS=0 "$SVC" create_addnmounts </dev/null >/dev/null 2>&1 || warn "'$SVC create_addnmounts' failed"

	# an upgrade keeps a blocker that was disabled as it is
	_enabled=0; "$SVC" enabled 2>/dev/null && _enabled=1
	[ "$_mode" = install ] || [ "$_enabled" = 1 ] || return 0

	# a running filter must run the new binary
	if filter_applied; then
		engine_up || return 0
	else
		filter_on || return 0
	fi
	if [ "$_enabled" = 0 ]; then
		DO_DIALOGS=0 "$SVC" enable </dev/null >/dev/null 2>&1 || warn "could not enable start at boot"
	fi
	start_later
}

remove() {
	echo $$ > "$BUSY_MARK"
	trap 'rm -f "$BUSY_MARK"; [ ! -f "$UCI_HELD" ] || mv -f "$UCI_HELD" "$UCI_DELTA"' EXIT
	trap '' HUP PIPE
	_one=0; use_instance && _one=1
	# changes someone has not committed yet must not go out with the commits below: set aside until the end
	_pending=$(uci -q changes dhcp)
	[ -z "$_pending" ] || mv -f "$UCI_DELTA" "$UCI_HELD" 2>/dev/null

	if [ -f "$CFG/doh-block" ]; then
		DOH_ACTIVE_CHECK=false sh /usr/lib/adblock-lean/abl-doh-block.sh off >/dev/null 2>&1
		[ ! -f "$CFG/doh-block" ] || warn "could not remove the firewall rule abl_doh_block: remove it by hand"
	fi
	# dnsmasq must not be left forwarding to a filter that is about to be deleted
	if ! filter_off; then
		warn "could not restore dnsmasq's upstream servers: using $FALLBACK_DNS"
		uci -q del_list "dhcp.@dnsmasq[0].server=127.0.0.1#5359"
		uci add_list "dhcp.@dnsmasq[0].server=$FALLBACK_DNS"
		uci commit dhcp && restart_dnsmasq
	fi
	# the proxies this package added: dnsmasq leaves them, so that they can be removed without losing DNS
	if [ "$_one" = 1 ] && [ -f "$DOH_MARK" ]; then
		# someone's half-made changes are not committed along with ours: the proxies keep serving then
		if [ -n "$_pending" ]; then
			warn "DHCP and DNS settings have unsaved changes: dnsmasq stays on the DoH proxies, keep https-dns-proxy"
		elif dns_from_proxies; then
			{ "$DOH_INIT" stop; "$DOH_INIT" disable; } >/dev/null 2>&1
			rm -f "$DOH_MARK"
			say "https-dns-proxy is no longer used; remove it with: apk del https-dns-proxy"
		fi
	fi

	rm -rf /tmp/abl-stats /tmp/abl-stats.state "$CFG/stats"
	DO_DIALOGS=0 luci_uninstall_rm_config=n "$SVC" uninstall </dev/null >/dev/null 2>&1 ||
		warn "'$SVC uninstall' did not finish (logread -e adblock-lean)"
	{ "$ENGINE_INIT" stop; "$ENGINE_INIT" disable; } >/dev/null 2>&1
	rm -rf /var/run/abl-engine /var/run/abl-engine-idx "$CFG/cachesize.saved"
	rm -f /etc/rc.d/S18abl-engine /etc/rc.d/S99adblock-lean /etc/rc.d/K04adblock-lean /etc/rc.d/S18adblock-lean-early \
		/etc/init.d/adblock-lean-early /lib/upgrade/keep.d/adblock-lean /var/log/abl_session.log*
	sed -i '/^abl-engine:/d' /etc/passwd /etc/group 2>/dev/null
	# adblock-lean removes its addnmount entries after its last restart of dnsmasq
	restart_dnsmasq || warn "dnsmasq did not restart"
	if [ "$_one" = 1 ] && [ "$PORT" != 0 ] && ! resolves "$PORT" openwrt.org 20; then
		warn "dnsmasq does not resolve names: check Network -> DHCP and DNS"
	fi
	say "your lists and settings are kept in $CFG"
}

case "${1:-}" in
	install|upgrade) setup "$1" ;;
	remove) remove ;;
	doh-on) doh_on ;;
	doh-off) doh_off ;;
	doh-status) doh_status ;;
	*) say "usage: $0 install|upgrade|remove|doh-on|doh-off|doh-status"; exit 1 ;;
esac
