# shellcheck shell=sh disable=SC2154,SC2034,SC3043
# adblock-lean-plus: the engine. A DNS filter (abl-engine) behind dnsmasq holds the block index; dnsmasq loads only a tiny file.

ABL_ENGINE_BIN="${ABL_ENGINE_BIN:-/usr/libexec/adblock-lean/abl-engine}"
ABL_ENGINE_PORT=5359
ABL_ENGINE_RUN="${ABL_ENGINE_RUN:-/var/run/abl-engine}"
ABL_ENGINE_SOCK="${ABL_ENGINE_RUN}/ctl.sock"
ABL_ENGINE_IDXDIR="${ABL_ENGINE_IDXDIR:-/var/run/abl-engine-idx}" # index files when there is no persistent dir (root only)
ABL_ENGINE_INDEX_PTR="${ABL_ENGINE_INDEX_PTR:-/etc/adblock-lean/native-index}" # one line: path of the live index (read by the init script)
ABL_ENGINE_UPSTREAMS="${ABL_ENGINE_UPSTREAMS:-/etc/adblock-lean/upstreams.conf}" # one 127.0.0.1:port per line (filter upstreams)
ABL_ENGINE_UCI_SAVED="${ABL_ENGINE_UCI_SAVED:-/etc/adblock-lean/uci-servers.saved}" # dnsmasq 'server' list as it was before apply
ABL_ENGINE_INIT="${ABL_ENGINE_INIT:-/etc/init.d/abl-engine}"

# Prints why the native engine can not be used and returns 1; returns 0 when every condition is met.
# Conditions: binary runs, exactly one blockset and one dnsmasq instance, no other resolver in
# dnsmasq (noresolv), https-dns-proxy does not rewrite the server list, and the dnsmasq 'server' list is the filter alone.
native_unusable_reason()
{
	[ -x "${ABL_ENGINE_BIN}" ] && "${ABL_ENGINE_BIN}" --version >/dev/null 2>&1 || { echo "binary '${ABL_ENGINE_BIN}' is missing or does not run"; return 1; }
	case "$("${ABL_ENGINE_BIN}" --api 2>/dev/null)" in [3-9]|[1-9][0-9]*) ;; *) echo "binary '${ABL_ENGINE_BIN}' is too old for these scripts (needs API 3): update it"; return 1 ;; esac
	local ids="${SET_IDS}"
	case "${ids# }" in ''|*" "*) echo "native engine supports exactly one blockset (found: '${ids}')"; return 1; esac
	local inst
	get_params "${ids# }" inst=dmsq_instances
	case "${inst# }" in ''|*" "*) echo "native engine supports exactly one dnsmasq instance (found: '${inst}')"; return 1; esac
	command -v uci >/dev/null 2>&1 || { echo "uci not found"; return 1; }
	[ "$(uci -q show dhcp | grep -c '=dnsmasq$')" = 1 ] || { echo "native engine needs exactly one dnsmasq section in /etc/config/dhcp"; return 1; }
	[ "$(uci -q get dhcp.@dnsmasq[0].noresolv)" = 1 ] || { echo "dnsmasq option noresolv is not 1: the ISP resolvers would bypass the filter"; return 1; }
	case "$(uci -q get https-dns-proxy.config.dnsmasq_config_update)" in ''|-) ;; *) echo "https-dns-proxy.config.dnsmasq_config_update is not '-': it would rewrite the server list"; return 1; esac
	# the general servers (not '/domain/ip' ones) must be the filter alone
	[ "$(uci -q get dhcp.@dnsmasq[0].dnssec)" != 1 ] || { echo "dnsmasq option dnssec is on: it needs its own cache, which the native engine turns off"; return 1; }
	local servers s general=
	servers="$(uci -q get dhcp.@dnsmasq[0].server)"
	for s in ${servers}; do case "${s}" in /*) ;; *) general="${general:+${general} }${s}" ;; esac; done
	[ "${general}" = "127.0.0.1#${ABL_ENGINE_PORT}" ] || { echo "the general dnsmasq servers are not the filter alone ('${general}'): run adblock-lean-plus-update"; return 1; }
	:
}

# 'disable' gave dnsmasq its own upstream servers back: a later start puts the filter between dnsmasq and the proxies again.
# Where the change can not be applied, native_require says why. Names that stop resolving: the change is undone.
native_dns_ensure()
{
	local i=0 uci_sh="${ABL_LIB_DIR:-/usr/lib/adblock-lean}/abl-native-uci.sh"
	[ "$(sh "${uci_sh}" status 2>/dev/null)" = applied ] && return 0
	# the uninstaller is running (its pid is in the file): it took the filter out on purpose
	local pid
	pid="$(cat "${ABL_UNINSTALL_MARK:-/var/run/abl-uninstalling}" 2>/dev/null)"
	[ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null && return 0	# BusyBox: kill -0 "" succeeds
	[ -x "${ABL_ENGINE_BIN}" ] && sh "${uci_sh}" apply >/dev/null 2>&1 || return 0
	log_msg "Putting the DNS filter back between dnsmasq and the DoH proxies."
	"${ABL_ENGINE_INIT}" enable >/dev/null 2>&1
	"${ABL_ENGINE_INIT}" restart >/dev/null 2>&1
	while [ ${i} -lt 20 ] && ! "${ABL_ENGINE_BIN}" ctl "${ABL_ENGINE_SOCK}" status >/dev/null 2>&1; do sleep 1; i=$((i+1)); done
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	i=0
	while [ ${i} -lt 20 ]
	do
		nslookup openwrt.org 127.0.0.1 >/dev/null 2>&1 && return 0
		sleep 1; i=$((i+1))
	done
	sh "${uci_sh}" revert >/dev/null 2>&1
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	"${ABL_ENGINE_INIT}" stop >/dev/null 2>&1
	reg_fail "Names did not resolve through the DNS filter: dnsmasq is back on its own servers."
	return 1
}

# Fails with the reason when the filter can not be used.
native_require()
{
	local why
	why="$(native_unusable_reason)" && return 0
	reg_fail "The DNS filter can not be used: ${why}."
	return 1
}

# 1: set ID; prints the directory where this set's index lives (next to the persistent blockset when there is one)
native_index_dir()
{
	local persist_mode persist_dir
	get_params "${1}" persist_mode persist_dir
	case "${persist_mode}" in
		manual|managed) [ -d "${persist_dir}" ] && { printf '%s\n' "${persist_dir}"; return; }
	esac
	# root's own directory: the filter (another user) must not be able to plant links where root writes
	mkdir -p "${ABL_ENGINE_IDXDIR}" && chmod 0755 "${ABL_ENGINE_IDXDIR}" || return 1
	printf '%s\n' "${ABL_ENGINE_IDXDIR}"
}

native_index_path() { local d; d="$(native_index_dir "${1}")" && printf '%s/abl-index.%s\n' "${d%/}" "${1}"; }

# Used inside gen_blockset(), instead of the sort/pack pipeline. It reads gen_blockset's locals (shell dynamic scope).
# Writes: ${out_f} (small dnsmasq file: ipv4 'bogus-nxdomain', test domain), the index at <index>.new, and the statistics
# files in ${proc_dir} exactly as the shell pipeline would (allow_stats, block_stats, uniq_stats, ipv4_block_stats).
native_gen_blockset()
{
	local index args='' first=1 idx_new idx_dir
	idx_dir="$(native_index_dir "${set_id}")" && try_mkdir -p "${idx_dir}" || return 1
	idx_new="${idx_dir%/}/abl-index.${set_id}.new"
	rm -f "${idx_new}" "${idx_new}.src"
	: > "${proc_dir}/b_names"

	for index in ${block_indexes}
	do
		# the name of each list, for the companion file (the query log says which list blocked a name)
		job_get_params "${index}" print_id && [ -n "${print_id}" ] && printf '%s %s\n' "${index}" "${print_id}" >> "${proc_dir}/b_names"
		print_set_parts "${index}" > "${proc_dir}/b_${index}" || return 1
		args="${args} --block ${index}:${proc_dir}/b_${index}${first:+:${adg_keep_f}}"
		first=
	done
	[ "${deduplication}" = 1 ] && args="${args} --dedup"
	[ "${whitelist_mode}" = 1 ] && args="${args} --whitelist"
	[ "${use_allowlist}" = 1 ] && [ -s "${merged_allow_f}" ] && args="${args} --allow 0:${merged_allow_f}"
	# shellcheck disable=SC2086
	"${ABL_ENGINE_BIN}" build --canary "${set_id}-nat-${ABL_TEST_DOM_BASE}" --out "${idx_new}" --names "${proc_dir}/b_names" --proc-dir "${proc_dir}" ${args} || { rm -f "${idx_new}" "${idx_new}.src"; return 1; }
	rm -f "${proc_dir}"/b_*
	"${ABL_ENGINE_BIN}" sum "${idx_new}" >/dev/null || { rm -f "${idx_new}"; return 1; }

	{
		if [ -n "${use_ipv4_blocklist}" ]
		then
			print_set_parts "${ipv4_block_indexes}" |
			${dedup_cmd_or_cat} |
			tee >(wc -w > "${proc_dir}/ipv4_block_stats") |
			${SED_CMD} 's/^/bogus-nxdomain=/' || exit 1
		fi
		# the filter caches and answers for the clients: dnsmasq caches nothing and tells the filter who asks (EDNS client
		# subnet, which the filter takes for its statistics and never forwards; dnsmasq adds it to every server it asks, also the
		# domain-specific ones such as /pool.ntp.org/: they get the LAN address /32, an IPv6 client its /64)
		# only where dnsmasq's own config does not set them: a second cache-size / add-subnet stops dnsmasq from starting
		native_conf_has cache-size || printf '%s\n' "cache-size=0"
		native_conf_has add-subnet || printf '%s\n' "add-subnet=32,64"
		# answered by dnsmasq itself: proves that the file was loaded; the filter is checked by native_health
		printf '%s\n' "address=/${set_id}-${ABL_TEST_DOM_BASE}/#"
	} | ${final_compr_or_cat_stdout} > "${out_f}"
}

# 1: set ID. Makes sure the filter runs on this set's index path: the file exists (an empty index when there is none yet:
# dnsmasq forwards everything to the filter, so it has to run before the lists are downloaded), the pointer for the init script
# says so, and the running process (if any) uses that path, else it is restarted. Waits (max 10 s) for the control socket.
native_service_ensure()
{
	local i=0 idx dir
	idx="$(native_index_path "${1}")" || return 1
	dir="${idx%/*}"
	try_mkdir -p "${dir}" || return 1
	if [ ! -f "${idx}" ]
	then
		: | "${ABL_ENGINE_BIN}" mkindex "${idx}" >/dev/null 2>&1 || { reg_fail "native engine: can not create an empty index."; return 1; }
		chmod 0644 "${idx}"
	fi
	native_set_ptr "${idx}" || return 1
	# starts at boot, before dnsmasq (an earlier 'disable' took the link away)
	[ -x "${ABL_ENGINE_INIT}" ] && "${ABL_ENGINE_INIT}" enable >/dev/null 2>&1
	if [ -S "${ABL_ENGINE_SOCK}" ]
	then
		case "$("${ABL_ENGINE_BIN}" ctl "${ABL_ENGINE_SOCK}" status 2>/dev/null)" in
			*"path=${idx}"*) return 0 ;;
		esac
		[ -x "${ABL_ENGINE_INIT}" ] || { reg_fail "native engine: init script ${ABL_ENGINE_INIT} is missing."; return 1; }
		"${ABL_ENGINE_INIT}" restart >/dev/null 2>&1
	else
		[ -x "${ABL_ENGINE_INIT}" ] || { reg_fail "native engine: init script ${ABL_ENGINE_INIT} is missing."; return 1; }
		"${ABL_ENGINE_INIT}" start >/dev/null 2>&1
	fi
	while [ ${i} -lt 40 ]
	do
		[ -S "${ABL_ENGINE_SOCK}" ] && "${ABL_ENGINE_BIN}" ctl "${ABL_ENGINE_SOCK}" status >/dev/null 2>&1 && return 0
		sleep 1 2>/dev/null || :
		i=$((i+1))
	done
	reg_fail "native engine: the filter did not start."
	return 1
}

# 1: file; writes the live index path for the init script (atomically)
native_set_ptr()
{
	printf '%s\n' "${1}" > "${ABL_ENGINE_INDEX_PTR}.tmp" && mv -f "${ABL_ENGINE_INDEX_PTR}.tmp" "${ABL_ENGINE_INDEX_PTR}"
}

# 1: set ID. Puts the index built by native_gen_blockset in service; the previous one stays as <index>.bk until
# native_drop_bk (success) or native_restore (failure). Without a new file nothing changes.
native_swap_in()
{
	local idx sum
	idx="$(native_index_path "${1}")" || return 1
	native_resume
	[ -f "${idx}.new" ] || return 0
	"${ABL_ENGINE_BIN}" sum "${idx}.new" >/dev/null || { reg_fail "native engine: the new index does not verify."; rm -f "${idx}.new"; return 1; }
	# the first swap of a run keeps the index that was in service; a retry must not replace it with a bad one
	# (with its companion file: after a restore the old index still says which list blocked a name)
	if [ -f "${idx}" ] && [ ! -e "${idx}.bk" ]
	then
		rm -f "${idx}.bk.src"
		ln -f "${idx}" "${idx}.bk" 2>/dev/null || cp -p "${idx}" "${idx}.bk" || return 1
		[ ! -f "${idx}.src" ] || ln -f "${idx}.src" "${idx}.bk.src" 2>/dev/null || cp -p "${idx}.src" "${idx}.bk.src" || :
	fi
	chmod 0644 "${idx}.new"
	# the companion file goes first: the filter takes it with the index it names (one that names another index is ignored)
	if [ -f "${idx}.new.src" ]
	then
		chmod 0644 "${idx}.new.src"
		mv -f "${idx}.new.src" "${idx}.src" || rm -f "${idx}.src"
	else
		rm -f "${idx}.src"
	fi
	mv -f "${idx}.new" "${idx}" || return 1
	native_service_ensure "${1}" || return 1
	sum="$("${ABL_ENGINE_BIN}" sum "${idx}")" || return 1
	"${ABL_ENGINE_BIN}" ctl "${ABL_ENGINE_SOCK}" reload "${sum}" >/dev/null || { reg_fail "native engine: the filter did not load the new index."; return 1; }
	:
}

# 1: set ID. The previous index back into service (the update failed after native_swap_in).
native_restore()
{
	local idx sum
	idx="$(native_index_path "${1}")" || return 1
	rm -f "${idx}.new" "${idx}.new.src"
	[ -f "${idx}.bk" ] || return 1
	if [ -f "${idx}.bk.src" ]; then mv -f "${idx}.bk.src" "${idx}.src" || rm -f "${idx}.src"; else rm -f "${idx}.src"; fi
	mv -f "${idx}.bk" "${idx}" || return 1
	[ -S "${ABL_ENGINE_SOCK}" ] || return 0
	sum="$("${ABL_ENGINE_BIN}" sum "${idx}")" || return 1
	"${ABL_ENGINE_BIN}" ctl "${ABL_ENGINE_SOCK}" reload "${sum}" >/dev/null
}

native_drop_bk() { local idx; idx="$(native_index_path "${1}")" && rm -f "${idx}.bk" "${idx}.bk.src" "${idx}.new" "${idx}.new.src"; }

# 1: set ID. The filter runs the index that is on disk, and a name that only the index blocks is blocked through dnsmasq.
native_health()
{
	local idx sum want="${1}-nat-${ABL_TEST_DOM_BASE}" status ns instance ns_ips port out
	idx="$(native_index_path "${1}")" || return 1
	# dnsmasq forwards to the filter alone (the test name below is NXDOMAIN from any server)
	native_unusable_reason >/dev/null 2>&1 || return 1
	sum="$("${ABL_ENGINE_BIN}" sum "${idx}")" || return 1
	status="$("${ABL_ENGINE_BIN}" ctl "${ABL_ENGINE_SOCK}" status 2>/dev/null)" || return 1
	case "${status}" in *"sha=${sum}"*) ;; *) return 1; esac
	get_params "${1}" instance=dmsq_instances
	instance="${instance%% *}"
	eval "ns_ips=\"\${NS__${instance}}\""
	ns=127.0.0.1 port=53
	for ns in ${ns_ips:-127.0.0.1}; do break; done
	case "${ns}" in *"#"*) port="${ns##*"#"}"; ns="${ns%"#${port}"}"; esac
	out="$(${NSLOOKUP_CMD:?} -port="${port}" -timeout=2 -retry=1 "${want}" "${ns}" 2>&1)"
	case "${out}" in *NXDOMAIN*) return 0; esac
	return 1
}

# The md5 of the dnsmasq file that dnsmasq runs with, and the dnsmasq processes which run with it: another restart in
# between may have loaded another file (tmpfs: gone after a reboot, then dnsmasq is restarted once).
native_dnsmasq_pids() # the router's dnsmasq, not this plugin's forwarder
{
	local p
	for p in $(pidof dnsmasq); do grep -qs forwarder.conf "/proc/${p}/cmdline" || echo "${p}"; done | sort -n | tr '\n' ' '
}
native_note_conf()
{
	local m
	get_params "${1}" install_path
	get_md5 m "${install_path}" && printf '%s %s\n' "${m}" "$(native_dnsmasq_pids)" > "${ABL_RUN_DIR}/native-conf-md5.${1}"
}

# True when the file installed now is the one dnsmasq was last started with by an update that passed all checks, and
# dnsmasq has not been restarted since.
native_conf_unchanged()
{
	local m old pids
	get_params "${1}" install_path
	get_md5 m "${install_path}" || return 1
	read -r old pids 2>/dev/null < "${ABL_RUN_DIR}/native-conf-md5.${1}" || return 1
	[ -n "${m}" ] && [ "${old}" = "${m}" ] && [ -n "${pids}" ] && [ "${pids% }" = "$(native_dnsmasq_pids | sed 's/ $//')" ]
}

# dnsmasq's generated config (from uci) already has this keyword (or uci sets cachesize, which becomes cache-size).
# ABL_DNSMASQ_CONFS: the files to look in (tests set it: a router or a test container has its own dnsmasq config)
native_conf_has() {
	# shellcheck disable=SC2086
	( set +f; grep -qsE "^${1}(=|\$)" ${ABL_DNSMASQ_CONFS:-/var/etc/dnsmasq.conf.* /etc/dnsmasq.conf} 2>/dev/null ) && return 0
	[ "${1}" = cache-size ] && [ -n "$(uci -q get dhcp.@dnsmasq[0].cachesize 2>/dev/null)" ] && return 0
	[ "${1}" = add-subnet ] && [ -n "$(uci -q get dhcp.@dnsmasq[0].addsubnet 2>/dev/null)" ] && return 0
	return 1
}
# stop / pause: the filter forwards everything. A file made by root says so (it survives a restart of the filter, which
# cannot write there); the filter's index stays, resume or the next index swap brings blocking back
native_pause_file() { echo "${ABL_ENGINE_IDXDIR}/paused"; }
native_applied() { [ -f "${ABL_ENGINE_UCI_SAVED}" ] && [ -x "${ABL_ENGINE_BIN}" ]; }
native_pause() {
	native_applied || return 1
	mkdir -p "${ABL_ENGINE_IDXDIR}" && : > "$(native_pause_file)" || return 1
	[ -S "${ABL_ENGINE_SOCK}" ] && "${ABL_ENGINE_BIN}" ctl "${ABL_ENGINE_SOCK}" pause >/dev/null 2>&1
}
native_resume() {
	rm -f "$(native_pause_file)"
	native_applied && [ -S "${ABL_ENGINE_SOCK}" ] && "${ABL_ENGINE_BIN}" ctl "${ABL_ENGINE_SOCK}" resume >/dev/null 2>&1
	:
}
