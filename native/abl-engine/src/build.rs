//! `abl-engine build`: gen_blockset() of abl-process.sh without the dnsmasq text: dedup with per-list unique counts,
//! allowlist / whitelist_mode, statistics, index. Names are handled by their 64-bit keys only (no strings are kept).
use crate::index;
use std::collections::HashSet;

pub struct Args {
    pub out: String,
    pub proc_dir: String,
    pub dedup: bool,
    pub whitelist: bool,
    pub test_domains: Vec<String>,
    pub local_blocklist: Option<String>,
    pub block: Vec<(String, String, Option<String>)>, // part index, file, adg important file
    pub allow: Vec<(String, String)>,
    pub adg_allow: Vec<String>, // adguard exception files of the block parts
    pub canary: Option<String>, // a name that is always blocked (not counted): lets the update check the whole chain
}

/// awk `$1`: fields are separated by blanks and tabs only (a CR or FF stays in the field)
fn first_token(l: &[u8]) -> &[u8] {
    let is = |c: &u8| *c == b' ' || *c == b'\t';
    let s = l.iter().position(|c| !is(c)).unwrap_or(l.len());
    let e = l[s..].iter().position(is).map_or(l.len(), |p| s + p);
    &l[s..e]
}

fn words(l: &[u8]) -> u64 {
    crate::part::wc_words(l)
}

fn lines(path: &str) -> Result<Vec<Vec<u8>>, String> {
    let b = std::fs::read(path).map_err(|e| format!("{}: {}", path, e))?;
    Ok(b.split(|&c| c == b'\n').filter(|l| !l.is_empty()).map(|l| l.to_vec()).collect())
}

/// Keys of every suffix of `name` with at least `min_labels` labels: (labels in suffix, is whole name, key)
fn suffix_keys(name: &[u8], mut f: impl FnMut(usize, bool, u64) -> bool) -> bool {
    let labels: Vec<&[u8]> = name.split(|&c| c == b'.').collect();
    let n = labels.len();
    // the awk loops go from the shortest suffix (2 labels) to the whole name
    for i in (0..n.saturating_sub(1)).rev() {
        let start = labels[..i].iter().map(|l| l.len() + 1).sum::<usize>();
        let suf = &name[start..];
        if f(n - i, i == 0, index::key(suf)) {
            return true;
        }
    }
    false
}

pub struct Stats {
    pub allow_cnt: u64,
    pub block_cnt: u64,
    pub entries: usize,
}

pub fn run(a: &Args) -> Result<Stats, String> {
    // 1. allow set: allow parts, then AdGuard exceptions not covered by the local blocklist, then test domains (whitelist mode)
    let mut allow_lines: Vec<Vec<u8>> = Vec::new();
    for (_, f) in &a.allow {
        allow_lines.extend(lines(f)?);
    }
    let mut part_allow: Vec<Vec<u8>> = if a.dedup {
        let mut v: Vec<Vec<u8>> = allow_lines.drain(..).collect();
        v.sort();
        v.dedup();
        v
    } else {
        allow_lines
    };
    if !a.whitelist {
        let mut covered: HashSet<u64> = HashSet::new();
        let have_local = if let Some(p) = &a.local_blocklist { std::fs::metadata(p).map_or(false, |m| m.len() > 0) } else { false };
        if have_local {
            for l in lines(a.local_blocklist.as_ref().unwrap())? {
                let mut d: Vec<u8> = first_token(&l).to_ascii_lowercase();
                if d.starts_with(b"*.") {
                    d.drain(..2);
                }
                // every suffix, from the TLD to the whole name
                let labels: Vec<&[u8]> = d.split(|&c| c == b'.').collect();
                for i in (0..labels.len()).rev() {
                    let start = labels[..i].iter().map(|l| l.len() + 1).sum::<usize>();
                    covered.insert(index::key(&d[start..]));
                }
            }
        }
        for f in &a.adg_allow {
            if std::fs::metadata(f).map_or(true, |m| m.len() == 0) {
                continue;
            }
            for l in lines(f)? {
                if have_local && covered.contains(&index::key(&l)) {
                    continue;
                }
                part_allow.push(l);
            }
        }
    }
    if a.whitelist {
        for d in &a.test_domains {
            part_allow.push(d.as_bytes().to_vec());
        }
    }
    if a.dedup {
        part_allow.sort();
        part_allow.dedup();
    }
    let allow_cnt: u64 = part_allow.iter().map(|l| words(l)).sum();
    let mut allow_exact: HashSet<u64> = HashSet::new();
    let mut allow_wild: HashSet<u64> = HashSet::new();
    let mut allow_wl: HashSet<u64> = HashSet::new(); // whitelist_filter(): every line that does not start with '*'
    for l in &part_allow {
        let t = first_token(l);
        if t.starts_with(b"*.") {
            allow_wild.insert(index::key(&t[2..]));
        } else {
            allow_exact.insert(index::key(t));
        }
        if !t.starts_with(b"*") {
            allow_wl.insert(index::key(t));
        }
    }
    // exact allow keys, also those of lines starting with '*' but not '*.' (awk: `$0 ~ /^\*\./` decides)
    // 2. block entries: (key, part index)
    let mut keep: HashSet<u64> = HashSet::new();
    for (_, _, imp) in &a.block {
        if a.whitelist {
            break;
        }
        if let Some(f) = imp {
            if std::fs::metadata(f).map_or(false, |m| m.len() > 0) {
                for l in lines(f)? {
                    keep.insert(index::key(first_token(&l)));
                }
            }
        }
    }
    let mut ents: Vec<(u64, u32)> = Vec::new();
    for (idx, f, _) in &a.block {
        let pi: u32 = idx.parse().map_err(|_| format!("bad part index {}", idx))?;
        for l in lines(f)? {
            let t = first_token(&l);
            if t.is_empty() {
                continue;
            }
            ents.push((index::key(t), pi));
        }
        // names are needed again for the suffix checks: do them in the same pass below
    }
    // Suffix checks need the names, so re-read per part (memory: one list at a time)
    let mut uniq: Vec<(u64, u32)> = Vec::new();
    // dedup + unique counts happen BEFORE the allowlist filter (uniq_stats is computed on the unfiltered list)
    if a.dedup {
        ents.sort_unstable();
        ents.dedup();
        let mut i = 0;
        while i < ents.len() {
            let mut j = i + 1;
            while j < ents.len() && ents[j].0 == ents[i].0 {
                j += 1;
            }
            if j - i == 1 {
                uniq.push(ents[i]);
            }
            i = j;
        }
    }
    // filter pass, per part, on names
    let mut seen: HashSet<u64> = HashSet::new();
    let mut block_cnt = 0u64;
    let mut wild = false;
    let mut block_keys: Vec<u64> = Vec::new();
    for (_, f, _) in &a.block {
        for l in lines(f)? {
            let t = first_token(&l);
            if t.is_empty() {
                continue;
            }
            let k = index::key(t);
            if a.dedup && !seen.insert(k) {
                continue;
            }
            let drop = if a.whitelist {
                // only subdomains of allowlist domains stay: strict suffix of >= 2 labels in the exact allow set
                !suffix_keys(t, |_, whole, key| !whole && allow_wl.contains(&key))
            } else if keep.contains(&k) {
                false
            } else if allow_exact.is_empty() && allow_wild.is_empty() {
                false
            } else {
                suffix_keys(t, |_, whole, key| allow_exact.contains(&key) || (!whole && allow_wild.contains(&key)))
            };
            if drop {
                continue;
            }
            block_cnt += words(&l);
            wild |= first_token(&l).starts_with(b"*.");
            block_keys.push(k);
        }
    }
    // 4. index: block keys (type 0), allow exceptions (type 1); a block entry wins over an allow entry of the same name
    let mut keys: Vec<u64> = block_keys;
    if let Some(c) = &a.canary {
        keys.push(index::key(c.to_ascii_lowercase().as_bytes()));
    }
    keys.sort_unstable();
    keys.dedup();
    let blocks: HashSet<u64> = keys.iter().copied().collect();
    for l in &part_allow {
        let t = first_token(l);
        let k = index::key(t);
        if !blocks.contains(&k) {
            keys.push(k | 1);
        }
    }
    keys.sort_unstable();
    keys.dedup();
    wild |= part_allow.iter().any(|l| first_token(l).starts_with(b"*."));
    let flags = if a.whitelist { index::FLAG_WHITELIST } else { 0 } | if wild { index::FLAG_WILDCARD } else { 0 };
    index::write(&a.out, flags, &keys).map_err(|e| e.to_string())?;
    // 3. statistics files
    let w = |name: &str, s: String| std::fs::write(format!("{}/{}", a.proc_dir, name), s).map_err(|e| e.to_string());
    w("allow_stats", format!("{}\n", allow_cnt))?;
    w("block_stats", format!("{}\n", block_cnt))?;
    if a.dedup {
        let mut per: std::collections::BTreeMap<u32, u64> = Default::default();
        for (_, p) in &uniq {
            *per.entry(*p).or_default() += 1;
        }
        let s: String = per.iter().map(|(p, c)| format!("{} {}\n", p, c)).collect();
        if !s.is_empty() {
            w("uniq_stats", s)?;
        }
    }

    Ok(Stats { allow_cnt, block_cnt, entries: keys.len() })
}

