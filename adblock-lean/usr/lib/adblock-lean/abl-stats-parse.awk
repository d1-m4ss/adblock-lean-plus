# abl-stats-parse.awk (adblock-lean-plus statistics, run by abl-stats.sh): turns dnsmasq's log-queries=extra lines
# into one record per query, hourly counters and hourly top lists.
# vars: D = state dir, LDOM = the local domain (uci dhcp domain, default lan), NOREC = 1: counters only, no records.
# Reads a chunk of the dnsmasq log; state survives between chunks in D/pending, D/hour and D/htop.
# Record (appended to D/r.cur): epoch TAB client TAB type TAB result TAB name; result: b blocked, c cache, f forwarded,
# l local (hosts/DHCP names), o other. Lines that are not about a query go to syslog (logger), as without the log.
BEGIN {
	FS = " "
	now = systime()
	# dnsmasq logs local time (it sees /etc/TZ in its jail); seconds of the local day now
	nowsod = strftime("%H", now) * 3600 + strftime("%M", now) * 60 + strftime("%S", now)
	if (LDOM == "") LDOM = "lan"
	while ((getline l < (D "/pending")) > 0) { split(l, a, "\t"); pend[a[1]] = substr(l, length(a[1]) + 2); np++ }
	close(D "/pending")
	if ((getline l < (D "/hour")) > 0) { split(l, h, " "); hk = h[1]; ht = h[2]; hb = h[3]; hc = h[4]; hf = h[5] }
	close(D "/hour")
	# this hour's counts per blocked name and per device (bounded: see prune()), for the hourly top lists
	while ((getline l < (D "/htop")) > 0) { split(l, a, "\t"); if (a[1] == "b") tb[a[2]] = a[3]; else td[a[2]] = a[3] }
	close(D "/htop")
	rec = D "/r.cur"; logger = (LOGGER != "" ? LOGGER : "logger -t dnsmasq -p daemon.info")
}
function epoch(t,   p, s, d) { # HH:MM:SS of the last day -> epoch (the log has no year or zone; the chunk is <= minutes old)
	split(t, p, ":"); s = p[1] * 3600 + p[2] * 60 + p[3]
	d = (nowsod - s + 86400) % 86400
	if (d > 86100) d -= 86400 # a line up to 5 min "ahead" of this clock is not from yesterday
	return now - d
}
# names answered locally rather than blocked: no dot, reverse lookups, the local domain
function localname(n) { return n !~ /\./ || n ~ /\.arpa$/ || n == LDOM || substr(n, length(n) - length(LDOM)) == "." LDOM }
# the hour's top lists go to D/tops: "<hour> b <count> <name>" (50 names) and "<hour> d <count> <device>" (10)
function tops(h,   n, cmd) {
	cmd = "sort -rn | head -n 50 | sed 's/^/" h " b /' >> " D "/tops"
	for (n in tb) printf "%d %s\n", tb[n], n | cmd
	close(cmd)
	cmd = "sort -rn | head -n 10 | sed 's/^/" h " d /' >> " D "/tops"
	for (n in td) printf "%d %s\n", td[n], n | cmd
	close(cmd)
	for (n in tb) delete tb[n]
	for (n in td) delete td[n]
}
function count(e, r, nm, dv,   k) {
	k = int(e / 3600) * 3600
	if (k != hk) {
		if (hk != "") { printf "%s %d %d %d %d\n", hk, ht, hb, hc, hf >> (D "/hours"); tops(hk) }
		hk = k; ht = hb = hc = hf = 0
	}
	ht++; if (r == "b") { hb++; tb[nm]++ } else if (r == "c") hc++; else if (r == "f") hf++
	td[dv]++
}
function done(s, r,   a, e) {
	if (!(s in pend)) return
	split(pend[s], a, "\t"); e = epoch(a[1])
	if (NOREC != 1) printf "%d\t%s\t%s\t%s\t%s\n", e, a[2], a[3], r, a[4] >> rec
	count(e, r, a[4], a[2]); delete pend[s]; np--; nrec++
}
# dnsmasq[pid]: <serial> <client>/<port> <what> <name> ...
$4 ~ /^dnsmasq\[[0-9]+\]:$/ && $5 ~ /^[0-9]+$/ && $6 ~ /\// {
	s = $5; w = $7; dump = 0
	if (w ~ /^query\[/) {
		t = substr(w, 7, length(w) - 7); c = $6; sub(/\/.*/, "", c)
		if (!(s in pend)) np++
		pend[s] = $3 "\t" c "\t" t "\t" $8
	} else if (w == "config") done(s, ($10 == "NXDOMAIN" || $10 == "0.0.0.0" || $10 == "::") && !localname($8) ? "b" : "l")
	else if (w == "cached" || w == "cached-stale") done(s, "c")
	else if (w == "forwarded") done(s, "f")
	else if (w ~ /^\// || w == "DHCP") done(s, "l")
	else if (w != "reply" && w != "validation" && w != "dnssec-query") done(s, "o")
	next
}
# SIGUSR1 output (the collector asks for it): per-server latency kept, the rest (and the cache dump that
# log-queries adds) dropped
$4 ~ /^dnsmasq\[/ && $5 == "server" && / avg\. latency [0-9]+ms$/ {
	sv = $6; sub(/:$/, "", sv); sent = $9; sub(/,$/, "", sent); fl = $13; sub(/,$/, "", fl); lat = $NF; sub(/ms$/, "", lat)
	up = up sprintf("%d %s %s %s %s\n", now, sv, lat, sent, fl); next
}
$4 ~ /^dnsmasq\[/ && ($5 == "time" || / dnsmasq\[[0-9]+\]: (cache size|queries forwarded|pool memory|child processes) /) { next }
# the cache dump runs from its header to the next query line (dnsmasq writes it in one go); a cap of 5 s on the
# clock keeps a quiet DNS from swallowing later messages
$4 ~ /^dnsmasq\[/ && $5 == "Host" && $6 == "Address" { dump = epoch($3); next }
dump && $4 ~ /^dnsmasq\[/ && epoch($3) - dump <= 5 { next }
{ dump = 0 }
# log-async queue overflow: counted, and still logged
/ log entries lost/ { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+$/ && $(i + 1) == "log") lost += $i }
# anything else (startup, DHCP, warnings): back to syslog
NF { print | logger }
END {
	close(logger)
	# queries that never got an answer line: kept for the next chunk, at most 2000 (oldest are not tracked: drop all)
	if (np > 2000) { for (s in pend) delete pend[s]; dropped = np; np = 0 }
	printf "" > (D "/pending")
	for (s in pend) printf "%s\t%s\n", s, pend[s] >> (D "/pending")
	close(D "/pending")
	if (hk != "") printf "%s %d %d %d %d\n", hk, ht, hb, hc, hf > (D "/hour")
	# this hour's per-name counts for the next chunk; over 20000 names only the 10000 most frequent are kept, so
	# memory stays bounded and a name seen often stays in (its count may start low after a cut: the top is
	# approximate for names near the cut)
	k = 0; for (n in tb) k++
	printf "" > (D "/htop"); close(D "/htop")
	if (k > 20000) {
		# sed, not awk: on the router "awk" is gawk (~6 MB); the \t below are real tabs in the command
		cmd = "sort -rn | head -n 10000 | sed 's/^\\([0-9]*\\) \\(.*\\)$/b\t\\2\t\\1/' >> " D "/htop"
		for (n in tb) printf "%d %s\n", tb[n], n | cmd
		close(cmd)
	} else for (n in tb) printf "b\t%s\t%d\n", n, tb[n] >> (D "/htop")
	for (n in td) printf "d\t%s\t%d\n", n, td[n] >> (D "/htop")
	close(D "/htop")
	if (lost) { while ((getline l < (D "/lost")) > 0) lost += l; close(D "/lost"); print lost > (D "/lost") }
	if (up != "") { printf "%s", up > (D "/upstream"); printf "%s", up >> (D "/upstream.hist") }
	printf "records %d pending %d dropped %d\n", nrec, np, dropped > "/dev/stderr"
}
