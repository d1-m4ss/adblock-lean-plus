# adblock-lean (adblock-lean-plus fork)

Base: upstream `lynxthecat/adblock-lean`, branch `next-version`, commit `1c1346e` (2026-09-30, unreleased).

## Changes against upstream

| Change | Upstream issue | Files |
|---|---|---|
| New list format `adguard` (option `adguard_block_lists`): AdGuard DNS filtering syntax converted to raw domains; `@@` exceptions go to the blockset allowlist; `important`, `badfilter`, blocking `dnsrewrite` supported; unsupported rules skipped and counted in the log | — | `usr/lib/adblock-lean/abl-process.sh`, `abl-lib.sh`, `abl-manage.sh`, `README.md` |
| AdGuard exceptions are safe by construction: not merged in whitelist mode; an exception never covers a domain (or a parent of a domain) from the local blocklist; `important` block rules (not disabled by `badfilter`) survive exceptions for parent domains; uppercase modifiers, CRLF lists handled; hosts lines only in the blocking `0.0.0.0`/`::` forms; IP-address rules and `localhost` names skipped | — | `abl-process.sh` |
| AdGuard `.example.com^` rules become `example.com` (no `*.` wildcard entries): on a GL.iNet GL-MT6000 with dnsmasq 2.93, 7 wildcard `local=/*.x/` lines in a 567k-domain blockset raised the average uncached lookup from ~78 ms to ~210 ms; removing them restored ~78 ms | — | `abl-process.sh` |
| Faster AdGuard conversion: fast path for `||domain^`, second pass only when the list has `badfilter`/`important` rules (PRO++: 29 s → 16 s with busybox awk) | — | `abl-process.sh` |
| All formats: strip UTF-8 BOM, drop lines starting with `!` or `[` (`[Adblock Plus]` headers) and cosmetic rules (`example.com##.ad`) | #210, #195 | `abl-process.sh` |
| With `deduplication=1`, the block lists are deduplicated together with their part index (`print_set_parts ... tag`, `dedup_count_uniq`), so each list's count of entries no other list has is logged (`Entries no other list has:`) for the web interface; the entries are written in the order dnsmasq sorts them (length ascending, then name descending, allowlist lines first), which shortens the DNS gap while dnsmasq loads (GL-MT6000, 1.66M domains: ~2 s instead of ~9 s); +8 s for 2M entries on a GL-MT6000 (measured before the new sort key) | — | `abl-process.sh`, `tests/test-uniq-count.sh` |
| Hagezi `-onlydomains` URL check no longer rejects NRD/DGA lists | #225 | `abl-process.sh` |
| Local block/allow lists are processed once (as raw), not once per list format | — | `abl-process.sh` |
| Early boot script `/etc/init.d/adblock-lean-early` (START=18, before dnsmasq): restores the conf-script of a persistent blockset whose md5 matches, so dnsmasq filters from its own start. `boot-cs.<id>` is saved only after the blockset passed the active checks, dropped on install failure, on `rm_blockset_config` and uninstall; blocksets without a config or with changed conf-dirs are not restored; the state check accepts the 'loaded by the early script, no RAM metadata yet' state (`11010`); the script is rewritten on start when its template changes | #226 | `adblock-lean`, `abl-manage.sh` |
| `/lib/upgrade/keep.d/adblock-lean` while enabled: sysupgrade with kept settings preserves scripts, config, enabled state and the early boot script; also the LuCI pages, the list status, the `boot-cs.<id>` files and a persistent blockset dir that is on the root filesystem (one on another mount survives by itself), so the early boot script filters from the first boot | #124, #211 | `adblock-lean` |
| Early boot script: if `https-dns-proxy`, added by the installer, is gone (a firmware upgrade without added packages), its servers (and `noresolv`) are removed from dnsmasq before it starts | — | `adblock-lean`, `tests/test-dns-fallback.sh` |
| A blockset whose test domains get no answer, while dnsmasq itself answers and none of them is blocked, is kept (the upstream DNS is down); before, it was removed together with the persistent file | — | `abl-manage.sh`, `tests/test-dns-fallback.sh` |
| Managed persistent blockset: the previous file stays on flash during an update (its backup is a copy), the new one is written as `.new` and renamed over it; with no room for both it is used from RAM and the previous file stays for the next boot. The persistent metadata file and `boot-cs.<id>` are replaced by a rename too (a hard reset left an empty metadata file, and the persistent blockset was then removed) | — | `abl-process.sh`, `abl-manage.sh`, `adblock-lean`, `tests/test-persist-write.sh` |
| At boot, a blockset which dnsmasq already loaded through the early boot script is checked without stopping and restarting dnsmasq (the DNS gap happened twice) | — | `abl-manage.sh`, `adblock-lean`, `tests/test-boot-load.sh` |
| `ABL_UPD_CHANNEL=local-fork`: upstream update check off, `update` refuses to run (it would replace the fork) | — | `adblock-lean` |
| Native engine (`engine=native`, opt-in, aarch64 routers): block index in a Rust filter (`native/abl-engine`) instead of a dnsmasq blockset; `abl-native.sh` (gate, index swap `.new`→`.bk`→`mv`→`ctl reload <sha>`, health check, pause), `abl-native-uci.sh` (apply/revert of dnsmasq's `server` list), init `abl-engine` (START=18), statistics from the filter; `engine=dnsmasq` path unchanged | — | `abl-native.sh`, `abl-native-uci.sh`, `etc/init.d/abl-engine`, `abl-lib.sh`, `abl-process.sh`, `abl-manage.sh`, `adblock-lean`, `abl-stats.sh` |
| Tests: `tests/test-*.sh` (run with busybox; `tools/ci.sh` of the repository runs them all) | — | `tests/` |

## List status for the web interface

After the parts of an update are processed, the result of every list is written to `/etc/adblock-lean/list-status`
(`list <ok|fail> <last attempt> <last good> <entries> <reason> <list>`; reasons: `http_<code>`, `net`, `content`, `few`,
`size`, `timeout`, `error`), and at the end of `start` a `run <time> <0|1>` line says whether newly generated lists got installed.
Entries of lists not processed for 30 days are dropped. On flash because the logs are in RAM and are rotated on every
start. A write that fails never fails the update. Files: `abl-process.sh` (`save_list_status`, `save_run_status`, the
failure reasons in `process_set_part` and `part_done_cb`), `adblock-lean` (`do_start`).

Also fixed there (upstream bug): `processing_done_cb` glued the lists of failed job IDs together without a separator,
so '1' and '2' named job 12, whose good list was then dropped.

Also fixed (upstream bug): `process_set_part` kept `rogue_element` from an earlier download attempt, so after an
answer that was not a list (a web page) a good answer on the retry still counted as failed
(`tests/test-list-retry.sh`).

When newly generated lists got installed, the figures of the web interface's list table go to
`/etc/adblock-lean/list-figures` (`at <time>`, then `<list>|<size>|<entries>|<entries no other list has>`), as the log
the pages read them from is gone after a reboot (`note_list_figures`, `save_list_figures`; on the sysupgrade keep-file;
`tests/test-list-figures.sh`).

## No stop at shutdown

`shutdown()` in `adblock-lean` does nothing. rc.common's default calls `stop` when the router shuts down or reboots,
which removed the blocklist and restarted dnsmasq without it: on the test router two DNS probes in a row got an
unfiltered answer while it shut down (`tests/test-boot-load.sh`).

## Package files in the sysupgrade keep-file

The package feed and its key, `/usr/share/adblock-lean/` and the package's notes (that it added the DoH proxies, which
time server exceptions it added, which DNS servers it put aside) are listed in `/lib/upgrade/keep.d/adblock-lean`, so
they survive a firmware upgrade.

## First start with a managed persistent blockset

A missing persistent blockset file at `start` in `managed` mode is normal (first start, after `sysupgrade`) and is
logged as information, not as an error.

## Install, update, upstream sync

See the README of the repository: installed and updated as `apk` packages; `tools/sync-upstream.sh` pulls upstream
`next-version` into this subtree. Re-run `tools/ci.sh` and test on a router after every sync; drop a
change once upstream has an equivalent.

## Known upstream-relevant finding

Raw lists may contain `*.domain` entries (`val_entry_regex` accepts them). With a large blockset, such wildcard
`local=` entries make dnsmasq 2.93 noticeably slower for every uncached query (see the table above). Worth reporting upstream.

**2026-12:** one engine. The DNS filter (`native/abl-engine`) replaced the dnsmasq blockset: the shell merge/pack pipeline,
the early boot restore of a blockset, the dnsmasq statistics collector and presets mini/small are gone, and the plugin is
for aarch64 only. Rows above about those describe earlier versions.

**2026-12 (later):** also mipsel_24kc (MT7621). The engine builds for `mipsel-unknown-linux-musl` (32-bit MIPS has no
64-bit atomics: `native/abl-engine/src/atomic64.rs` puts a lock behind the same calls there); `get.sh` accepts the
arch and the feed has `apk/mipsel_24kc`.
