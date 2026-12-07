# 🛡️ adblock-lean-plus

**Network-wide ad and tracker blocking for OpenWrt routers: small, fast, managed from LuCI.**

Every device in your home network (phones, TVs, consoles, laptops) gets ads, trackers and malware domains blocked at
the router, with no app on the device. Upstream DNS is encrypted (DoH). A light replacement for AdGuard Home on a router,
built on [adblock-lean](https://github.com/lynxthecat/adblock-lean) and dnsmasq.

[✨ Features](#-features) · [📊 Numbers](#-numbers) · [📸 Screenshots](#-screenshots) · [🚀 Install](#install) ·
[🔄 Update](#update) · [🗑️ Uninstall](#uninstall) · [🔁 From AdGuard Home](#-if-you-already-run-adguard-home) ·
[🔧 Details](#-how-it-works) · [🙏 Thanks](#-thanks)

![How an update works: the lists are downloaded, converted, sorted with duplicates dropped, tested and loaded into dnsmasq; RAM goes up during the update and back to the size of the new set](docs/how-it-works.gif)

## ✨ Features

| | |
|---|---|
| 🧠 **Light** | 1.2 million blocked domains in about 100 MB of RAM, or about 27 MB with the experimental [native engine](#-native-engine-experimental-flint-2-only) (Flint 2 only); DNS, blocking and encrypted DNS together. AdGuard Home took 160–480 MB in our comparison |
| 📋 **Any list** | HaGeZi, OISD, AdGuard lists (AdGuard syntax with exceptions), hosts files, plain domain lists; AdGuard's list catalog built in |
| 🖱️ **LuCI pages** | status, lists you can switch off without deleting, which list failed to download and why, router memory, "would this domain be blocked?", backup and import |
| 📊 **Statistics** (optional) | queries and blocks per hour, top blocked names, busiest devices, upstream answer times, a searchable query log; with the native engine it also shows which list blocked a name ([details](#statistics-and-query-log)) |
| 🚪 **Encrypted DNS bypass** (optional) | one switch stops devices from going around the filter with their own DoH/DoT ([details](#blocking-encrypted-dns-bypass-switch)) |
| 🔐 **Encrypted upstream** (suggested) | three DoH servers (Cloudflare, AdGuard unfiltered, Quad9); the fastest is used, a failing one is skipped |
| ⏱️ **No gap after reboot** | optional: the saved blocklist is loaded before dnsmasq starts, so filtering works from the first answer |
| 📦 **One installer** | looks at your router, asks, shows the plan, installs; checks DNS afterwards and rolls back if it stops working |
| 🔄 **Updates itself** | lists once a day; on routers with 512 MB of RAM or more the old list keeps filtering until the new one has been tested |

Everything optional is off by default; without statistics no query is logged. What you give up compared with AdGuard Home: per-client rules.

## 📊 Numbers

GL.iNet GL-MT6000 (Flint 2, 4 × Cortex-A53, 1 GB RAM), OpenWrt 25.12, DoH upstreams. adblock-lean-plus: about 1.2
million blocked domains (HaGeZi Pro++ and TIF, OISD big, AdGuard lists). AdGuard Home: the side-by-side comparison
with seven lists described below.

| | AdGuard Home | adblock-lean-plus (dnsmasq) | adblock-lean-plus (native engine) |
|---|---|---|---|
| 🧠 RAM: DNS, blocking and DoH together | 162–483 MB | about 100 MB | **about 27 MB** |
| 📊 Statistics and query log | included | +8.5 MB, 0.2 % CPU | inside the filter, log capped at about 2 MB |
| ⚡ Answer time, cached / blocked (median, from a LAN client) | 3 ms / 3–4 ms | 2 ms / 2 ms | not measured from a client (the filter's own work: about 0.2 ms) |
| 🔄 Full list update | in the background | about 50 s, once a day | about 50 s, once a day |

With the dnsmasq engine RAM grows with the list size; with the native engine the list costs 8 bytes per name and the
filter's cache and query log are capped, so it stays flat (about 16 MB for the filter after a day of traffic).
HaGeZi advises 2 GB of RAM for AdGuard Home with its full threat list.

<details>
<summary><b>How these were measured, and other engines we tried</b></summary>

#### Against AdGuard Home

The same seven blocklists in both (AdGuard DNS filter, AdGuard Popup Hosts, HaGeZi Pro++, TIF medium, three HaGeZi
"native" lists), DoH upstreams in both. adblock-lean-plus ran on a second dnsmasq instance next to AdGuard Home; DNS
benchmark from a LAN client.

| | AdGuard Home | adblock-lean-plus |
|---|---|---|
| Blocking result on a 2011-domain test set | reference | identical (incl. 203 exceptions and 8 custom blocks) |
| Memory (RSS) | 1.0.0: 162–244 MB; 0.107.80: 247–483 MB | **52 MB** (dnsmasq 46 + DoH proxies 6) |
| With HaGeZi TIF full (1.1M domains) | HaGeZi recommends ≥ 2 GB RAM | dnsmasq 110 MB; ≥ 428 MB stayed free during updates |
| Cached answer, median | 3 ms | 2 ms |
| Blocked domain, median | 3–4 ms | 2 ms |
| Uncached queries | depend on the upstream | no consistent difference |
| List update (7 lists) | in the background | 51 s (TIF full: 140 s), once a day |
| Filtering right after boot | yes | with `--persist` (early boot script), also after a firmware upgrade; otherwise after the lists are loaded |
| Web UI cost | always running | none unless a page is open; no measurable effect on DNS latency |
| Statistics and query log | yes | optional, off by default |
| Per-client rules | yes | no |

AdGuard Home latencies come from runs of 0.107.80 and 1.0.0. The web UI figure was measured before the resources block
was added to the status page.

#### Other engines we tried

The pilot before the fork, same lists, DoH through `https-dns-proxy`:

| | adblock-lean 0.8.1 | adblock-fast 1.2.4 |
|---|---|---|
| All lists loaded | yes (AdGuard lists converted by hand) | no: AdGuard Popup Hosts failed to parse |
| Memory | about 52 MB | about 52 MB |
| CPU for 9000 benchmark queries | 16.7 s | 45.8 s |
| List download and load | 17 s | 80 s, ended with an error |

CPU was no argument against AdGuard Home in our runs (13.9 s, measured at another time); the gain is memory.

</details>

## 📸 Screenshots

| Status | Statistics (optional) |
|---|---|
| [![Status](docs/screenshots/overview.png)](docs/screenshots/overview.png) | [![Statistics](docs/screenshots/statistics.png)](docs/screenshots/statistics.png) |
| **Lists** | **AdGuard Home's list catalog** |
| [![Lists](docs/screenshots/subscriptions.png)](docs/screenshots/subscriptions.png) | [![Catalog](docs/screenshots/adguard-catalog.png)](docs/screenshots/adguard-catalog.png) |

Rendered from this repository's pages with data from a router running it (footstrap theme; device names in the
statistics replaced; the catalog in the LuCI default theme).

## ✅ Requirements

- OpenWrt 23.05 or newer (adblock-lean's minimum) with dnsmasq 2.86+, `apk` or `opkg`.
- About 6 MB free on `/overlay`; with `--persist` 15 MB more, or 25 MB more with preset huge. An update needs room for
  the saved list twice; with less, updates keep working from RAM, the saved list is not refreshed and the log says
  "No room on flash". The list preset follows the router's RAM, as in adblock-lean:
  mini (64 MB), small (128 MB), medium (256 MB), large (512 MB), huge (1 GB: HaGeZi Pro + TIF full).
- **128 MB or less is tight.** On a 128 MB x86 VM (105 MB usable) preset small left 7 MB free at the lowest during an
  update, with the DoH proxies running; real routers may have less to spare. The installer therefore does not install
  the DoH proxies there unless you ask for them (`--doh`; they take about 9 MB).
- LuCI for the web pages (optional).

> ⚠️ Used daily on a GL.iNet GL-MT6000 (Flint 2) with OpenWrt 25.12, and checked in x86-64 VMs with OpenWrt 25.12
> and 24.10. OpenWrt 23.05, other hardware and a firmware upgrade on a real router have not been tried: save a router
> backup first. Reports are welcome.

## 🚀 Install, update, uninstall

All three are one command **on the router** (`ssh root@192.168.1.1`). Nothing else is needed: no `git`, no unpacking.

### Install

```sh
wget -qO /tmp/get.sh https://raw.githubusercontent.com/d1-m4ss/adblock-lean-plus/main/get.sh && sh /tmp/get.sh
```

It downloads the latest version and starts the installer, which looks at the router, asks about each part (Enter takes
the suggested answer) and shows the plan. **Nothing changes before you confirm it.** If it finds another DNS resolver
(AdGuard Home, stubby, unbound, …) or `https-dns-proxy` already installed, it suggests leaving your DNS setup alone.

<details>
<summary><b>All installer options</b></summary>

Options answer the questions in advance, e.g. `sh /tmp/get.sh --gui --doh`. Without a terminal (and without `-y`) only what the options ask for is
done.

| Option | What it does |
|---|---|
| *(none)* | in a terminal: ask. The blocker itself (scripts, configs, dnsmasq `addnmount` entries) is always installed |
| `--gui` / `--no-gui` | LuCI pages: Services → Adblock-lean-plus |
| `--doh` / `--no-doh` | `apk update` (or `opkg update`), then https-dns-proxy with the three DoH upstreams (config written first, so the package leaves dnsmasq and the firewall alone). An existing config is kept; the installer stops if it lets the package rewrite dnsmasq or the firewall |
| `--doh-gui` | also `luci-app-https-dns-proxy` to edit the DoH upstreams in LuCI |
| `--use-doh` / `--keep-dns` | point dnsmasq at the DoH proxies (the default with `--doh`) / leave its upstreams alone |
| `--utils` / `--no-utils` | gawk, GNU sed, coreutils-sort: list processing is faster with them |
| `--preset NAME` | mini, small, medium, large or huge (default: chosen from RAM) |
| `--lists adguard` | add AdGuard DNS filter and AdGuard Popup Hosts to the preset's HaGeZi lists |
| `--persist` | keep the blockset on flash: filtering right after boot and after a firmware upgrade, but ~10 MB rewritten on every update (good for eMMC/SSD/USB), and router backups grow by as much (see "After an OpenWrt firmware upgrade" under [Uninstall](#uninstall)) |
| `--instance NAME` | dnsmasq instance to filter (needed only when there are several) |
| `--start`, `--enable` | download the lists now; start at boot (`--no-start`, `--no-enable`) |
| `--upgrade` | replace the scripts of an existing installation, keep configs |
| `-y`, `--yes` | ask nothing, take the suggested answers |
| `--native`, `--native-file PATH` | also install the [native engine](#-native-engine-experimental-flint-2-only)'s binary (Flint 2 only); it stays off until switched on |
| `--dry-run` | check the router and show the plan; change nothing |

</details>

<details>
<summary><b>The router can not download from GitHub, or you prefer to install from your computer</b></summary>

Download [the archive](https://codeload.github.com/d1-m4ss/adblock-lean-plus/tar.gz/refs/heads/main) on your computer,
unpack it and run in its directory (macOS or Linux; it copies the files over SSH, extra SSH options go in `SSH_OPTS`):

```sh
./install.sh root@192.168.1.1
```

</details>

### Update

```sh
adblock-lean-plus-update
```

Lists, names, local allow/block entries, schedule and DNS settings are kept. Answer yes to starting now (1–3 minutes;
DNS pauses for a few seconds), then log out of LuCI and back in (old page still there: reload without the browser
cache, Ctrl+F5 or Cmd+Shift+R).

"not found"? An older version is installed: run the [Install](#install) command once, it offers to upgrade.

Blocklists need no command: they update by themselves once a day between 05:00 and 06:00.

### Uninstall

```sh
adblock-lean-plus-uninstall
```

It asks whether to keep your settings and whether to remove the DoH proxies (suggested if the installer added them),
shows the plan and waits for your confirmation. Before the proxies go, dnsmasq gets the DNS servers of your internet
connection back (or `1.1.1.1` if there are none); if DNS would stop working, nothing is removed. Of the plain-DNS
exceptions for time servers it removes only those the installer added and noted; yours stay (so do those added by an
earlier version, which kept no note: the uninstaller lists them). If you keep the proxies but not the settings and
the installer has noted exceptions that stay, that note is the one file left in `/etc/adblock-lean`.

| Option | What it does |
|---|---|
| `-y`, `--yes` | ask nothing: remove the blocker, its settings, the web pages and the DoH proxies the installer added |
| `--keep-settings` | keep `/etc/adblock-lean` for a later install |
| `--keep-doh` / `--remove-doh` | keep the DoH proxies and DNS settings / remove them even if the installer did not add them |
| `--dry-run` | show the plan; change nothing |

The speed-up tools (gawk, sed, coreutils-sort) are ordinary OpenWrt packages and stay installed.

<details>
<summary><b>After an OpenWrt firmware upgrade</b></summary>

Not tested on a real firmware upgrade yet: what follows is how it is built to behave. Save a router backup and a
[backup](#backup-and-import) of the plugin settings first.

Upgrade OpenWrt with Attended Sysupgrade (LuCI: System → Attended Sysupgrade, or `owut`), which builds an image that
includes your installed packages (the DoH proxies among them). While "start at boot" is on, the upgrade keeps the
scripts, settings, these commands, the web pages and the list status, and a blocklist kept on flash. Filtering then
works from the first boot. Without the blocklist on flash it starts once the lists are downloaded, about two minutes
after boot. With "start at boot" off nothing is kept: save a [backup](#backup-and-import) first and install again
afterwards.

The web pages and the blocklist are kept only by versions from 2026-11-27 on, once they have started once. With an
older version, run `adblock-lean-plus-update` after the upgrade to get the pages back.

**Router backups get bigger with the blocklist on flash.** The files a firmware upgrade keeps are also what a router
backup (System → Backup, `sysupgrade -b`) contains, so every such backup includes the saved blocklist: about +9 MB
for 1.2 million domains. Without it backups stay small, and the lists are downloaded again after an upgrade.

A plain `sysupgrade` that keeps the settings drops added packages such as `https-dns-proxy` while dnsmasq still
forwards to it. While "start at boot" is on and the installer added the proxies, the next boot takes their addresses
out of dnsmasq, which then uses the internet connection's DNS servers (**not encrypted**); to get DoH back, run
`adblock-lean-plus-update --doh --use-doh`. In any other setup DNS stops working: give dnsmasq the internet
connection's DNS back, then update:

```sh
for p in 5053 5054 5055; do uci -q del_list dhcp.@dnsmasq[0].server="127.0.0.1#$p"; done
uci -q delete dhcp.@dnsmasq[0].noresolv; uci commit dhcp; /etc/init.d/dnsmasq restart
```

</details>

## 🔁 If you already run AdGuard Home

<details>
<summary><b>Moving from AdGuard Home, step by step</b></summary>

AdGuard Home (AGH) and adblock-lean-plus both want to be the router's DNS on port 53, so AGH goes first.
Two common AGH setups exist; check yours with `netstat -lntup | grep ':53 '`:

- **AGH on port 53**, dnsmasq moved to another port (e.g. 54) and used by AGH for local names. Most guides do this.
- **dnsmasq on port 53**, forwarding to AGH (e.g. `server=127.0.0.1#5353` or DHCP option 6 pointing clients to AGH).

### 1. Note what to carry over

Save the AGH config first (`/etc/adguardhome/adguardhome.yaml`, older packages: `/etc/adguardhome.yaml`) and note:

| In AGH | In adblock-lean-plus |
|---|---|
| Blocklists (Filters → DNS blocklists) | the same URLs: LuCI → Adblock-lean-plus → Subscriptions → "AdGuard catalog…" or "Add URL" (format is detected), or `install.sh --lists adguard` for AdGuard DNS filter + Popup Hosts |
| Allowlists, custom `@@` rules | local allowlist (Subscriptions page) |
| Disallowed domains, custom block rules | local blocklist (Subscriptions page) |
| DNS rewrites | `uci add_list dhcp.@dnsmasq[0].address='/name/ip'` |
| Upstream DNS (DoH) | `--doh` (Cloudflare, AdGuard unfiltered, Quad9) or your own in `/etc/config/https-dns-proxy` |
| Domain-specific upstreams `[/domain/]ip` | `uci add_list dhcp.@dnsmasq[0].server='/domain/ip'` |
| Statistics and query log | optional, off by default |
| Per-client rules | not available |

### 2. Give port 53 back to dnsmasq

Do this from a wired or Wi-Fi client you can test with, and keep a way back (AGH stays installed until step 3).

```sh
/etc/init.d/adguardhome stop
uci -q delete dhcp.@dnsmasq[0].port          # AGH-on-53 setup: dnsmasq back to port 53
uci -q del_list dhcp.@dnsmasq[0].server='127.0.0.1#5353'   # your forward to AGH, if any (see below)
uci set dhcp.@dnsmasq[0].noresolv='0'        # for now use the WAN's DNS servers
uci set dhcp.@dnsmasq[0].cachesize='10000'   # AGH setups often set 0 (AGH did the caching)
uci commit dhcp && /etc/init.d/dnsmasq restart
```

`uci get dhcp.@dnsmasq[0].server` lists dnsmasq's upstreams: remove the ones pointing to AGH (the port above is an
example) and old general upstreams the same way; keep per-domain entries such as `/lan.example/10.0.0.2`.

If DHCP option 6 or a firewall redirect points clients to AGH's address or port, point it at the router / port 53.
Open a few sites from a client. If something fails: `/etc/init.d/adguardhome start` and restore the old values.

### 3. Remove AdGuard Home

```sh
/etc/init.d/adguardhome disable
apk del adguardhome                     # opkg: opkg remove adguardhome
rm -rf /etc/adguardhome /var/lib/adguardhome   # config and work dir (query log), after your backup
```

### 4. Install adblock-lean-plus

On the router:

```sh
wget -qO /tmp/get.sh https://raw.githubusercontent.com/d1-m4ss/adblock-lean-plus/main/get.sh && sh /tmp/get.sh
```

Answer yes to the DoH proxies and to pointing dnsmasq at them, add your lists from step 1 on the
Subscriptions page, then check from a client: `nslookup doubleclick.net` → no address (NXDOMAIN, with lists that
block it), normal sites resolve.

**No-gap variant:** install while AGH still answers (the lists load into dnsmasq on its other port): answer yes to
starting now, and no to pointing dnsmasq at the DoH proxies if AGH forwards to dnsmasq. Then do steps 2–3 and, if you
skipped it, run `adblock-lean-plus-update --use-doh`; filtering starts the moment dnsmasq takes port 53.

</details>

## 🔧 How it works

### What happens to your DNS settings

If you let the installer point dnsmasq at the DoH proxies, it

1. checks that the proxies answer,
2. replaces dnsmasq's general upstream servers with them (per-domain entries such as `/lan.example/10.0.0.2` are kept),
3. resolves the names of your time servers over plain DNS (`server=/pool.ntp.org/1.1.1.1` and `1.0.0.1`),
4. restarts dnsmasq and checks that it resolves; if not, the previous settings are put back. Time server names that
   do not resolve over plain DNS (blocked on your network) get no exception.

Step 3 matters after a long power cut: a router has no battery clock, encrypted DNS needs a correct time (TLS
certificates), and setting the time needs DNS. The time server names are the only queries that leave unencrypted.

The installer does not change dnsmasq's port and does not touch the firewall.

### DoH upstreams

<details>
<summary><b>Changing them, what happens if they fail</b></summary>

[`config/https-dns-proxy`](config/https-dns-proxy) runs three proxies on `127.0.0.1:5053/5054/5055`. dnsmasq sends
each query to the fastest of them and re-tests the others from time to time, so one failing proxy is skipped; there is
deliberately no plain-DNS fallback (dnsmasq has no "fallback only" mode, so a plain server would also get normal
traffic). Each proxy resolves its DoH host through
its `bootstrap_dns` addresses only.

To change them: LuCI → Services → HTTPS DNS Proxy (`--doh-gui`), or edit `/etc/config/https-dns-proxy` and
`/etc/init.d/https-dns-proxy restart`. Keep `dnsmasq_config_update '-'` unless you want the package to rewrite dnsmasq.

**If all three stop answering at once** (a network that blocks DoH, an outage of HTTPS to them): names already in
dnsmasq's cache still work, new ones time out after 5 s. Filtering keeps working, and DNS comes back by itself within
seconds once the servers are reachable again (measured on a VM).

To check whether the proxies answer (`Address:` lines mean yes):

```sh
nslookup -port=5053 openwrt.org 127.0.0.1
```

To use the internet connection's DNS servers (not encrypted) until DoH works again:

```sh
for p in 5053 5054 5055; do uci -q del_list dhcp.@dnsmasq[0].server="127.0.0.1#$p"; done
uci -q delete dhcp.@dnsmasq[0].noresolv; uci commit dhcp; /etc/init.d/dnsmasq restart
```

Back to DoH afterwards:

```sh
adblock-lean-plus-update --use-doh
```

</details>

### Lists

<details>
<summary><b>Formats, what works over DNS, list status, unique entries</b></summary>

- **Formats:** AdGuard syntax (`||domain^`, `@@` exceptions, `$important`, `$badfilter`, blocking `$dnsrewrite`),
  plain domains, hosts files. dnsmasq-format lists are refused (adblock-lean builds that itself).
- **Browser lists do not work over DNS.** uBlock Origin lists (cosmetic rules, URL parameters, paths) give almost
  nothing: e.g. 70 usable rules out of 669 in "Privacy Essentials". The LuCI page checks a URL's content when you add
  it and warns or refuses.
- Rules that dnsmasq can not express are skipped and counted in the log: wildcards inside a name, regexes,
  `$client`/`$denyallow` and similar, whole-TLD rules (`||xyz^`). `.example.com^` blocks `example.com` too.
- HaGeZi lists are fastest as adblock-lean short ids (`hagezi:pro.plus`, plain domains): no conversion needed.

### List status

A list that can not be downloaded is skipped and the update goes on without it, so the pages say which one it was:

- **Lists** page, column **Last update**: updated, failed (with the reason and when it last worked), switched off, or
  not updated yet.
- **Overview**: a warning on top when a list failed or when an update did not install new lists; a sign on every row of
  the list table.

Reasons: HTTP error, server not reachable, timed out, not a block list, too few usable entries (also a web page served
as an AdGuard or hosts list), larger than the size limit, processing failed. A list that moved and is no longer served
at the old address shows up this way; an abandoned list that can still be downloaded does not. The results are kept in
`/etc/adblock-lean/list-status` (two or three small writes per update), so they survive a reboot and, while "start at
boot" is on, a firmware upgrade. They appear after the
first update with this version.

The figures of the list table on the **Overview** page (size, entries, unique entries) are kept the same way, in
`/etc/adblock-lean/list-figures`, written when an update installs new lists for every blockset.

### Which lists add little

The list table on the **Overview** page has a column **Unique**: how many of a block list's domains none
of your other lists has. A list where that is under 1% gets an orange sign: almost all of it is already blocked by
the others, so switching it off loses little and saves its download and processing time on every update (the router's
memory stays about the same, as dnsmasq holds each domain once anyway). Example from the test router: HaGeZi Pop-up ads had
71,315 domains, 72 of them in no other list. Counted during the update's
deduplication (that step took about 8 s longer for 2 million entries on a GL-MT6000, where the old lists keep
filtering meanwhile), so the figures change only after the next update and are not shown when `deduplication` is off.
Domains of your allowlist are counted too, as they are removed only after this step.

</details>

### Backup and import

LuCI → Services → Adblock-lean-plus, section **Backup**: "Download backup" saves one JSON file with the subscriptions
(including the switched-off ones and your names for them), the local allowlist and blocklist, the update schedule, "start at boot",
the [encrypted DNS bypass switch](#blocking-encrypted-dns-bypass-switch) and the [statistics](#statistics-and-query-log) setting
(off / counters / query log; not the data); "Import…" restores them, for example on a new router. The router checks the whole file
before anything is written; then choose "Update lists now". A backup made before December 2026 has no switch and no statistics
setting: importing it leaves both as they are. Not in the file: DNS/DoH settings, the [native engine](#-native-engine-experimental-flint-2-only)
(it changes dnsmasq's DNS servers: set it up again by hand), the size limits of the preset and other options of the adblock-lean
config files (such as allowlist-only mode), and the statistics page's "show the answer times of the upstream servers" (kept in
the browser). A hand-written update schedule (not "daily at …") is saved but not restored. Importing "start at boot: no" also stops blocking.

<details>
<summary><b>What the backup contains</b></summary>

This backup is a small JSON file. The router's own backup (System → Backup) is a different thing: with the blocklist
kept on flash it also contains that blocklist, about 10 MB.

</details>

### Input limits

<details>
<summary><b>Allowed characters</b></summary>

List addresses and names are restricted, on the page and again on the router: an `http(s)` URL (up to 500 characters
of letters, digits and `. _ ~ : / ? % + @ , -`) or a short id such as `hagezi:pro`; a name of up to 80 letters, digits,
spaces and `. , : ' ( ) / + & _ -` (any alphabet). The local allowlist and blocklist take one domain per line
(letters, digits, `. _ -`, optionally `*.`) and `#` comments with the same characters as names plus `#` and `*`; the
domain check takes a plain domain name.

</details>

### Blocking encrypted DNS bypass (switch)

[![The switch on the Overview page](docs/screenshots/doh-switch.png)](docs/screenshots/doh-switch.png)

Optional and **off by default**: neither the installer nor an update turns it on. Use it if devices in your network
go around the filter with their own encrypted DNS, e.g. browsers with "secure DNS" (in their default mode they then
fall back to the router). Switch it in *Services → Adblock-lean-plus → Overview → Block encrypted DNS bypass*, or on
the router with `sh /usr/lib/adblock-lean/abl-doh-block.sh on|off|status`.

<details>
<summary><b>How it works, what stops working, what it costs</b></summary>

- **On** adds the list `hagezi:doh` and the firewall rule `firewall.abl_doh_block` (reject tcp/udp 853 forwarded from
  `lan`), then updates the lists. A list or an equivalent rule that you already have is noted as yours.
- If `hagezi:doh` can not be downloaded (HaGeZi's GitHub and its GitLab mirror both unreachable), the switch still
  goes on: the rule blocks port 853 at once, the list stays in the settings and is taken in by the next successful
  update. The Overview shows a warning while the last update could not download it. If the list downloaded but
  adblock-lean still kept its previous blocklist (e.g. the new one failed its checks), the switch puts everything back.
- **Off** removes exactly what *On* added; yours stay, and so does the rule if you edited it. If the lists cannot be
  downloaded then, the settings are still switched off and the old blocklist stays until the next successful update.
- The list counts as yours under any of its names (`hagezi:doh`, the full bypass list, their HaGeZi URLs, in any
  block list setting).
- Before changing anything it refuses if the firewall config has unapplied changes or adblock-lean is busy; after the
  change it checks that nothing else changed and that the router resolves names, otherwise it puts everything back.
- Cost: about 3,600 domains in the blocklist (`hagezi:doh` lists DoH/DoT servers only) and one firewall rule.
- Stops working: iCloud Private Relay, Cloudflare WARP registration, devices set to a fixed DoT server, Chrome set to
  one DoH provider (no answers until set back to automatic). Firefox on "Max Protection" shows a warning page for
  each site, with a button to use the router's DNS for it.
- VPN apps such as Tailscale, Surfshark or NordVPN keep working: `hagezi:doh` has only the public DNS servers of some
  VPN providers (Surfshark, NordVPN, Mullvad), so just their encrypted DNS used outside the tunnel is blocked. A few
  small self-hosted VPNs that serve DoH under the same name are in it too. HaGeZi's full "Encrypted DNS/VPN/Proxy
  bypass" list blocks the VPN services themselves.
- Not covered: DoH to a server reached by IP address; zones other than `lan`.
- To see whether anything hits the rule: `nft list ruleset | grep Block-DoT` (packet counters since the last firewall
  reload).

</details>

### Statistics and query log

Optional and **off by default**. *Services → Adblock-lean-plus → Statistics*: the **Statistics** switch (takes effect at once)
and, while it is on, "Keep the query log" (on by default; off keeps counters and top lists only, without who asked for what)
and "Show the answer times of the upstream DNS servers" (a setting of the browser). On the router:
`sh /usr/lib/adblock-lean/abl-stats.sh on counts|log`, `off`, `status`.

<details>
<summary><b>What is counted, where it is kept, what it costs</b></summary>

- **Counters and top lists:** queries per hour for the last 24 hours (allowed / blocked), how many came from the cache,
  the most blocked names and the busiest devices (merged from hourly top lists: approximate), and how fast the
  upstream DoH/DNS servers answer (dnsmasq's own per-server mean, asked for every hour and every 5 minutes while a
  page of this app is open). The Overview shows one line of it.
- **Query log** ("Keep the query log"): 50 queries per page, newest first, filter *blocked / allowed*, search by name,
  device or address; device names come from the DHCP leases. Times are shown as on the router (its time zone, 24 hours).
  *Allowed · cache* means the answer came from the cache; *Allowed*, from an upstream DNS server (the DoH proxies or any
  other). It shows which device asked for which name: tell the
  people using your network, or keep to counters.
- Everything is in RAM (`/tmp/abl-stats`): at most 6 MB of query log on routers with 512 MB of RAM or more (2 MB
  below; the oldest is dropped, so how many hours it covers depends on your traffic), and it starts anew after a reboot.
  Only the setting is on flash. *Off* removes the data and turns dnsmasq's query log off.
- How: dnsmasq logs every query (`log-queries=extra`) to `/var/run/dnsmasq/abl-q.log`, set in its conf-dir; every 10 s
  a collector (service `adblock-lean-stats`, restarted by procd if it ends) renames the file, has dnsmasq open a new one
  and counts the renamed one with BusyBox awk. Lines that are not about a query go back to the system log. If the log
  ever grows past 4 MB (nothing is reading it), the collector turns logging off and the page says so.
- Cost, measured on a GL-MT6000 (Filogic 830) at about 15,000 queries an hour, 8 hours: the collector 0.2 % of the
  CPU (all four cores), dnsmasq 0.2 % more than without the log, about 8.5 MB of RAM for the data and +0.5 ms on the
  median answer time from a Wi-Fi client (3.1 → 3.7 ms); no log lines lost. At boot the setting is in place before
  dnsmasq starts, so there is no extra restart.
- Several dnsmasq instances are not supported (the switch refuses).

</details>

### Firewall (optional)

adblock-lean-plus needs no firewall changes: clients use the router as DNS (DHCP option 6) and dnsmasq filters.
Devices with a hard-coded DNS server (e.g. 8.8.8.8) bypass it; a redirect sends their plain DNS to the router:

<details>
<summary><b>Redirect plain DNS of devices with a hard-coded server</b></summary>

```sh
uci set firewall.dns_redirect=redirect
uci set firewall.dns_redirect.name='Force-DNS-to-router'
uci set firewall.dns_redirect.src='lan'
uci set firewall.dns_redirect.src_dport='53'
uci set firewall.dns_redirect.dest_port='53'
uci set firewall.dns_redirect.proto='tcp udp'
uci set firewall.dns_redirect.target='DNAT'
uci commit firewall && /etc/init.d/firewall reload
```

Encrypted DNS inside apps and browsers (DoH/DoT) can not be redirected; the
[switch above](#blocking-encrypted-dns-bypass-switch) blocks the names of public DoH servers and port 853, so most
browsers fall back to the router.

</details>

## 🦀 Native engine (experimental, Flint 2 only)

By default dnsmasq holds the whole block list in RAM (about 90 MB for 1.2 million names). The native engine replaces
that with a small Rust filter, `abl-engine`, built for the GL-MT6000 Flint 2 (`aarch64`):
dnsmasq → filter (`127.0.0.1:5359`) → DoH proxies. The filter keeps the list as 8 bytes per name, has its own cache and
collects the statistics; dnsmasq stays as the router's DNS with almost nothing loaded.

- **Install the binary:** `adblock-lean-plus-update --native` (downloaded from this project's release, SHA256 checked;
  a binary you have: `--native-file PATH`). Nothing about DNS changes yet. Later runs of `adblock-lean-plus-update`
  replace the binary by themselves.
- **Switch it on** (by hand for now; the filter starts with an empty index and forwards everything until the lists
  are loaded):

  ```sh
  sed -i '/^engine=/d' /etc/adblock-lean/global.conf && echo 'engine="native"' >> /etc/adblock-lean/global.conf
  sh /usr/lib/adblock-lean/abl-native-uci.sh apply   # dnsmasq's upstream servers move to the filter
  /etc/init.d/abl-engine start && /etc/init.d/dnsmasq restart && /etc/init.d/adblock-lean start
  ```

- **Back to dnsmasq:** `sh /usr/lib/adblock-lean/abl-native-uci.sh revert`, set `engine="dnsmasq"` in `global.conf`, then
  `/etc/init.d/dnsmasq restart; /etc/init.d/abl-engine stop; /etc/init.d/abl-engine disable; /etc/init.d/adblock-lean start`
  (`service adblock-lean disable` does the first steps by itself).

<details>
<summary><b>Conditions and details</b></summary>

- **Allowed only when:** one blockset, one dnsmasq instance, `noresolv=1`, `https-dns-proxy.dnsmasq_config_update` empty or `-`,
  no other common `server` entries. Otherwise the engine stays `dnsmasq` and says why.
- `apply` also sets dnsmasq `cachesize` to 0 (the filter has the cache; `revert` puts the old value back) and refuses with `dnssec` on. dnsmasq also adds the client subnet (`add-subnet=32,64`) so that the filter can tell the devices apart: domain-specific servers such as `/pool.ntp.org/1.1.1.1` get the IPv4 address of the asking device (a private one) and, for IPv6 devices, only its /64 prefix (IPv6 devices then count as one per network).
  Restarting the filter (statistics on/off, an update of the binary) is a short outage of DNS: dnsmasq has no cache to cover it.
- **Statistics** (LuCI pages, query log) come from the filter instead of the collector: percentages with counts, queries per
  hour split into blocked / allowed from the cache / allowed and asked of an upstream server, one answer-time line per DoH server, the filter's own answer time
  (about 0.2 ms), top lists you can click to filter the log.
- **Which list blocked a name:** the build writes a companion file `<index>.src` (one byte per name, +1.2 MB beside the
  index: on flash when the blocklist is kept there, otherwise in `/var/run`, which is RAM). The filter does not load it:
  it reads one byte per blocked query, in the query log mode only. The query log shows the list under the
  name; of a name in several lists the first is shown. `abl-engine check --index F --list NAME` prints it too.
- **Stop / Pause** make the filter forward everything; **Start / Resume** bring blocking back.
- `revert` is also done by `disable`, `uninstall` and, with no binary after a sysupgrade, at boot.
- **If the filter does not start** DNS is closed (SERVFAIL), not open: procd restarts it; see the system log (`abl-engine`).
- `max_blockset_size_KB` does not apply to the native engine (the index is ~8 bytes per name).
- The filter runs as its own user `abl-engine`; its control socket is `/var/run/abl-engine/ctl.sock`.

</details>

## 🛠️ For maintainers

- Code and changes: [`adblock-lean/`](adblock-lean/) ([FORK-NOTES](adblock-lean/FORK-NOTES.md)),
  [`luci-app/`](luci-app/) ([FORK-NOTES](luci-app/FORK-NOTES.md)), [`config/https-dns-proxy`](config/https-dns-proxy).
- Upstream changes (in a git checkout): `tools/sync-upstream.sh` pulls adblock-lean (`next-version`) and the LuCI app
  (`main`) into their subtrees; resolve conflicts, run the tests, test on a router.
- Tests: `sh tools/ci.sh` (on the router or with BusyBox) runs the syntax checks and every `adblock-lean/tests/test-*.sh`;
  GitHub Actions runs it in OpenWrt 25.12 and 24.10 containers.
- `docs/how-it-works.gif` is made from `docs/how-it-works.svg` (CSS animation, 16 s): one screenshot every 0.1 s in a
  browser, joined with ImageMagick (`magick -delay 10 -loop 0 f-*.png -layers Optimize how-it-works.gif`).
- Versions are release dates, `YYYY.MM.DD` (a second release on one day: `.2`), shown on the Overview page and by
  `service adblock-lean version`. `sh tools/release.sh` sets today's date, commits and tags `v<version>`; publish with
  `git push origin main v<version>`.
- Native engine: `native/abl-engine` (Rust), built by `.github/workflows/native.yml` (`tools/native-build.sh`); a release carries
  `abl-engine-aarch64-musl` and `SHA256SUMS`. The binary API (`abl-engine --api`) must match what the scripts need.
- adblock-lean's own `update` command is disabled in this fork: it would replace the fork with the upstream version.
- The `luci-app/` subtree's upstream package feed and `.apk` are not used: that build is for adblock-lean 0.8.x.

## 🙏 Thanks

This project is mostly other people's good work, put together:

| Project | Authors | What it gives us |
|---|---|---|
| [adblock-lean](https://github.com/lynxthecat/adblock-lean) (GPL-2.0) | lynxthecat, friendly-bits and contributors | the blocking engine this fork is built on |
| [luci-app-adblock-lean](https://github.com/Wildside-UK/luci-app-adblock-lean) (GPL-2.0) | Wildside-UK | the base of the web pages |
| [https_dns_proxy](https://github.com/aarond10/https_dns_proxy) | aarond10 and contributors | the DoH client |
| [https-dns-proxy for OpenWrt](https://github.com/mossdef-org/https-dns-proxy) and its LuCI app | Stan Grishin and the OpenWrt LuCI community | packaging, service and settings page |
| [HaGeZi DNS blocklists](https://github.com/hagezi/dns-blocklists) | HaGeZi | the default lists |
| [AdGuard Hostlists Registry](https://github.com/AdguardTeam/HostlistsRegistry) | AdGuard and list authors | AdGuard DNS filter and the list catalog |
| [OISD](https://oisd.nl), [Steven Black's hosts](https://github.com/StevenBlack/hosts), [Dandelion Sprout](https://github.com/DandelionSprout/adfilt) | their authors | ready-made lists |
| [cbuijs/hagezi](https://github.com/cbuijs/hagezi) | cbuijs | a ready-made combined list |
| [yokoffing/filterlists](https://github.com/yokoffing/filterlists) | yokoffing | recommendations behind the preset selection |
| [dnsmasq](https://thekelleys.org.uk/dnsmasq/doc.html) and [OpenWrt](https://openwrt.org) | Simon Kelley, the OpenWrt developers | what it all runs on |

Blocklists belong to their authors and keep their own licences. This repository is GPL-2.0 ([LICENSE](LICENSE)).
