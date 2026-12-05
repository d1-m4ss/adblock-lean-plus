//! `abl-engine part`: one list, byte-for-byte what `process_set_part` of abl-process.sh does between the size limit and the
//! compression step (sanitize -> format conversion -> count -> lowercase -> rogue-element check). See native-poc/CONTRACT.md.
use std::collections::{HashMap, HashSet};

pub type Line = Vec<u8>;

/// Text split into lines the way sed sees it. `last_nl` is false when the input did not end with a newline.
pub struct Lines {
    pub v: Vec<Line>,
    pub last_nl: bool,
}

pub fn split_lines(b: &[u8]) -> Lines {
    let mut v: Vec<Line> = b.split(|&c| c == b'\n').map(|l| l.to_vec()).collect();
    let last_nl = b.last() == Some(&b'\n');
    if last_nl || b.is_empty() {
        v.pop();
    }
    Lines { v, last_nl: last_nl || b.is_empty() }
}

pub fn join_lines(l: &Lines) -> Vec<u8> {
    let mut o = Vec::new();
    let n = l.v.len();
    for (i, x) in l.v.iter().enumerate() {
        o.extend_from_slice(x);
        if i + 1 < n || l.last_nl {
            o.push(b'\n');
        }
    }
    o
}

fn is_sp(c: u8) -> bool {
    c == b' ' || c == b'\t'
}
fn is_ws(c: u8) -> bool {
    matches!(c, b' ' | b'\t' | b'\n' | b'\r' | 0x0b | 0x0c)
}

/// sanitize_part(): sed "1s/^BOM//; s/^[ \t]*//; /^[![]/d; /#/{ /^[^ \t#]*#[@$?%]*#[^ \t]/d; s/#.*$//; }; s/[ \t]*$//; /^$/d"
pub fn sanitize(input: &[u8]) -> Lines {
    let mut src = split_lines(input);
    let nsrc = src.v.len();
    let mut out: Vec<Line> = Vec::with_capacity(nsrc);
    let mut last_emitted_is_last = false;
    for (i, l) in src.v.iter_mut().enumerate() {
        let mut s: &[u8] = l;
        if i == 0 && s.starts_with(&[0xef, 0xbb, 0xbf]) {
            s = &s[3..];
        }
        let st = s.iter().position(|&c| !is_sp(c)).unwrap_or(s.len());
        let mut s = &s[st..];
        if matches!(s.first(), Some(b'!') | Some(b'[')) {
            continue;
        }
        if s.contains(&b'#') {
            if cosmetic(s) {
                continue;
            }
            // s/#.*$//: GNU sed's `.` does not match an invalid UTF-8 byte, so the match starts at the first '#'
            // whose rest is valid UTF-8
            if let Some(h) = (0..s.len()).find(|&i| s[i] == b'#' && std::str::from_utf8(&s[i + 1..]).is_ok()) {
                s = &s[..h];
            }
        }
        let mut e = s.len();
        while e > 0 && is_sp(s[e - 1]) {
            e -= 1;
        }
        let s = &s[..e];
        if s.is_empty() {
            continue;
        }
        out.push(s.to_vec());
        last_emitted_is_last = i + 1 == nsrc;
    }
    Lines { v: out, last_nl: if last_emitted_is_last { src.last_nl } else { true } }
}

/// /^[^ \t#]*#[@$?%]*#[^ \t]/
fn first_char_ok(b: &[u8]) -> bool {
    (1..=4.min(b.len())).any(|n| std::str::from_utf8(&b[..n]).is_ok())
}

fn cosmetic(s: &[u8]) -> bool {
    let mut i = 0;
    while i < s.len() && !is_sp(s[i]) && s[i] != b'#' {
        i += 1;
    }
    if i >= s.len() || s[i] != b'#' {
        return false;
    }
    if std::str::from_utf8(&s[..i]).is_err() {
        return false; // [^ \t#]* does not match invalid bytes
    }
    i += 1;
    while i < s.len() && matches!(s[i], b'@' | b'$' | b'?' | b'%') {
        i += 1;
    }
    i + 1 < s.len() && s[i] == b'#' && !is_sp(s[i + 1]) && first_char_ok(&s[i + 1..])
}

fn hosts_prefix(s: &[u8]) -> Option<usize> {
    if s.starts_with(b"0.0.0.0") {
        Some(7)
    } else if s.starts_with(b"::") {
        Some(2)
    } else {
        None
    }
}

/// name: [^. \t]+([.][^. \t]+)+
fn is_host_name(n: &[u8]) -> bool {
    let mut labels = 0;
    for lab in n.split(|&c| c == b'.') {
        if lab.is_empty() || lab.iter().any(|&c| is_sp(c)) || std::str::from_utf8(lab).is_err() {
            return false;
        }
        labels += 1;
    }
    labels >= 2
}

/// conv_hosts_to_raw(): sed -nE (drop "0.0.0.0 0.0.0.0", keep `0.0.0.0|:: name`), then label-inverting sort/compress.
pub fn conv_hosts(input: &Lines) -> Lines {
    let mut names: Vec<Line> = Vec::new();
    for l in &input.v {
        let mut st = 0;
        while st < l.len() && is_ws(l[st]) {
            st += 1;
        }
        let Some(p) = hosts_prefix(&l[st..]) else { continue };
        let rest = &l[st + p..];
        let ws1 = rest.iter().take_while(|&&c| is_ws(c)).count();
        if ws1 == 0 {
            continue;
        }
        // delete: prefix \s+ prefix \s*$
        let after = &rest[ws1..];
        if let Some(q) = hosts_prefix(after) {
            if after[q..].iter().all(|&c| is_ws(c)) {
                continue;
            }
        }
        // keep: \s+ greedy with backtracking, name to the end of the line
        let mut found: Option<&[u8]> = None;
        for k in (1..=ws1).rev() {
            if is_host_name(&rest[k..]) {
                found = Some(&rest[k..]);
                break;
            }
        }
        if let Some(n) = found {
            names.push(n.to_vec());
        }
    }
    // awk invert labels | sort | sed /^$/d | awk compress | awk invert back
    let inv = |n: &[u8]| -> Line {
        let mut parts: Vec<&[u8]> = n.split(|&c| c == b'.').collect();
        parts.reverse();
        parts.join(&b'.')
    };
    let mut v: Vec<Line> = names.iter().map(|n| inv(n)).collect();
    v.sort();
    v.retain(|l| !l.is_empty());
    let mut out: Vec<Line> = Vec::new();
    if let Some(first) = v.first() {
        let mut dom = first.clone();
        for l in &v[1..] {
            let mut pat = dom.clone();
            pat.push(b'.');
            if !contains(l, &pat) {
                out.push(dom);
                dom = l.clone();
            }
        }
        out.push(dom);
    }
    Lines { v: out.iter().map(|n| inv(n)).collect(), last_nl: true }
}

fn contains(h: &[u8], n: &[u8]) -> bool {
    n.is_empty() || h.windows(n.len()).any(|w| w == n)
}

pub struct AdgOut {
    pub block: Lines,
    pub allow: Vec<Line>,
    pub imp: Vec<Line>,
    pub skipped: u64,
}

struct Rule {
    dom: Line,
    allow: bool,
    imp: bool,
}

fn valid_dom(r: &[u8]) -> bool {
    let ok = |c: u8| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_' || c == b'-';
    let mut labels = 0;
    for lab in r.split(|&c| c == b'.') {
        if lab.is_empty() || !lab.iter().all(|&c| ok(c)) {
            return false;
        }
        labels += 1;
    }
    labels >= 2
}

fn dnsrewrite_ok(v: &[u8]) -> bool {
    let mut v = v;
    if v.last() == Some(&b'.') {
        v = &v[..v.len() - 1];
    }
    matches!(v, b"nxdomain" | b"refused" | b"0.0.0.0" | b"::" | b"ad-block.dns.adguard.com" | b"noerror;cname;ad-block.dns.adguard.com")
}

/// awk parse(): None = unsupported rule
fn parse_rule(line: &[u8]) -> Option<Rule> {
    let mut rule = line;
    let mut allow = false;
    let mut imp = false;
    if rule.starts_with(b"@@") {
        allow = true;
        rule = &rule[2..];
    }
    if let Some(p) = rule.iter().position(|&c| c == b'$') {
        let mods = &rule[p + 1..];
        rule = &rule[..p];
        if !mods.is_empty() {
            for m in mods.split(|&c| c == b',') {
                if m == b"important" {
                    imp = true;
                    continue;
                }
                if !allow && m.starts_with(b"dnsrewrite=") && dnsrewrite_ok(&m[11..]) {
                    continue;
                }
                return None;
            }
        }
    }
    let mut r: &[u8] = rule;
    if r.starts_with(b"||") {
        r = &r[2..];
    } else if r.starts_with(b"|") || r.starts_with(b".") {
        r = &r[1..];
    } else if let Some(p) = hosts_prefix(r).filter(|&p| r.get(p).map_or(false, |&c| is_sp(c))) {
        let t = r[p..].iter().take_while(|&&c| is_sp(c)).count();
        r = &r[p + t..];
    } else if r.starts_with(b"0.0.0.0") || r.starts_with(b"::") {
        // regex /^(0\.0\.0\.0|::)[ \t]+/ did not match: nothing is removed
    }
    if r.last() == Some(&b'|') {
        r = &r[..r.len() - 1];
    }
    if r.last() == Some(&b'^') {
        r = &r[..r.len() - 1];
    }
    if !valid_dom(r) {
        return None;
    }
    if r.iter().all(|&c| c.is_ascii_digit() || c == b'.') || r == b"localhost" || r.starts_with(b"localhost.") {
        return None;
    }
    Some(Rule { dom: r.to_vec(), allow, imp })
}

fn has_mod(line: &[u8], m: &[u8]) -> bool {
    // /[$,]m(,|$)/
    let n = m.len();
    if line.len() < n + 1 {
        return false;
    }
    for i in 0..line.len() - n {
        if (line[i] == b'$' || line[i] == b',') && &line[i + 1..i + 1 + n] == m && (i + 1 + n == line.len() || line[i + 1 + n] == b',') {
            return true;
        }
    }
    false
}

fn replace_first(s: &[u8], pat: &[u8], rep: &[u8]) -> Vec<u8> {
    if let Some(p) = s.windows(pat.len()).position(|w| w == pat) {
        let mut o = s[..p].to_vec();
        o.extend_from_slice(rep);
        o.extend_from_slice(&s[p + pat.len()..]);
        o
    } else {
        s.to_vec()
    }
}

/// conv_adguard_to_raw()
pub fn conv_adguard(input: &Lines) -> AdgOut {
    let lines: Vec<Line> = input
        .v
        .iter()
        .map(|l| {
            let mut t: Vec<u8> = lower_awk(l);
            if t.last() == Some(&b'\r') {
                t.pop();
            }
            t
        })
        .collect();
    let two = lines.iter().any(|l| {
        let s: Vec<u8> = lower_awk(l);
        has_any(&s, b"$badfilter") || has_any(&s, b",badfilter") || has_any(&s, b"$important") || has_any(&s, b",important")
    });
    let mut bad: HashSet<Line> = HashSet::new();
    let mut important: HashSet<Line> = HashSet::new();
    let mut imp_out: Vec<Line> = Vec::new();
    if two {
        let mut imp_rule: Vec<(Line, Line)> = Vec::new();
        let mut imp_seen: HashSet<Line> = HashSet::new();
        for l in &lines {
            if has_mod(l, b"badfilter") {
                let mut t = l.clone();
                if t.ends_with(b"$badfilter") {
                    t.truncate(t.len() - 10);
                }
                t = replace_first(&t, b",badfilter,", b",");
                if t.ends_with(b",badfilter") {
                    t.truncate(t.len() - 10);
                }
                t = replace_first(&t, b"$badfilter,", b"$");
                bad.insert(t);
            } else if let Some(r) = parse_rule(l) {
                if !r.allow && r.imp && imp_seen.insert(l.clone()) {
                    imp_rule.push((l.clone(), r.dom));
                }
            }
        }
        for (r, d) in &imp_rule {
            if !bad.contains(r) {
                important.insert(d.clone());
                imp_out.push(d.clone());
            }
        }
    }
    let mut block: Vec<Line> = Vec::new();
    let mut allow: Vec<Line> = Vec::new();
    let mut skipped = 0u64;
    for l in &lines {
        if fast_rule(l) {
            if l[2..l.len() - 1].iter().all(|&c| c.is_ascii_digit() || c == b'.') {
                skipped += 1;
            } else if !bad.contains(l) {
                block.push(l[2..l.len() - 1].to_vec());
            }
            continue;
        }
        if has_mod(l, b"badfilter") || bad.contains(l) {
            continue;
        }
        let Some(r) = parse_rule(l) else {
            skipped += 1;
            continue;
        };
        if r.allow {
            if !r.imp && important.contains(&r.dom) {
                continue;
            }
            allow.push(r.dom);
        } else {
            block.push(r.dom);
        }
    }
    AdgOut { block: Lines { v: block, last_nl: true }, allow, imp: imp_out, skipped }
}

/// gawk tolower() (musl, UTF-8 aware even with LANG unset; VERIFIED in openwrt/rootfs 25.12.6): per-character towlower,
/// U+0130 -> 'i'; bytes that are not valid UTF-8 stay unchanged.
fn lower_awk(l: &[u8]) -> Vec<u8> {
    let mut o = Vec::with_capacity(l.len());
    let mut rest = l;
    loop {
        match std::str::from_utf8(rest) {
            Ok(t) => {
                push_lower(&mut o, t);
                break;
            }
            Err(e) => {
                let (ok, bad) = rest.split_at(e.valid_up_to());
                push_lower(&mut o, std::str::from_utf8(ok).unwrap());
                let n = e.error_len().unwrap_or(bad.len());
                o.extend_from_slice(&bad[..n]);
                rest = &bad[n..];
            }
        }
    }
    o
}

fn push_lower(o: &mut Vec<u8>, t: &str) {
    let mut buf = [0u8; 4];
    for c in t.chars() {
        let mut it = c.to_lowercase();
        let lc = if c == '\u{130}' { 'i' } else if it.len() == 1 { it.next().unwrap() } else { c };
        o.extend_from_slice(lc.encode_utf8(&mut buf).as_bytes());
    }
}

fn has_any(h: &[u8], n: &[u8]) -> bool {
    contains(h, n)
}

/// /^\|\|[a-z0-9_-]+([.][a-z0-9_-]+)+\^$/
fn fast_rule(l: &[u8]) -> bool {
    l.len() > 4 && l.starts_with(b"||") && l.ends_with(b"^") && valid_dom(&l[2..l.len() - 1])
}

/// ^[[:alnum:]-]+$|^(\*|[[:alnum:]_-]+)([.][[:alnum:]_-]+)+$
/// [[:alnum:]] follows musl + GNU sed 4.9 (Alpine container): alphabetic characters and ASCII digits match; the exact set of musl's iswalpha differs for some code points (UNVERIFIED on the router's sed).
pub fn valid_entry(s: &[u8]) -> bool {
    let Ok(s) = std::str::from_utf8(s) else { return false };
    let an = |c: char| c.is_alphabetic() || c.is_ascii_digit();
    if !s.is_empty() && s.chars().all(|c| an(c) || c == '-') {
        return true;
    }
    let lab = |l: &str| !l.is_empty() && l.chars().all(|c| an(c) || c == '_' || c == '-');
    let mut it = s.split('.');
    let first = it.next().unwrap_or("");
    if !(first == "*" || lab(first)) {
        return false;
    }
    let mut n = 0;
    for l in it {
        if !lab(l) {
            return false;
        }
        n += 1;
    }
    n >= 1
}

pub fn valid_ipv4(s: &[u8]) -> bool {
    let parts: Vec<&[u8]> = s.split(|&c| c == b'.').collect();
    parts.len() == 4
        && parts.iter().all(|p| {
            !p.is_empty()
                && p.len() <= 3
                && p.iter().all(|c| c.is_ascii_digit())
                && (p.len() == 1 || p[0] != b'0')
                && std::str::from_utf8(p).ok().and_then(|x| x.parse::<u32>().ok()).map_or(false, |n| n <= 255)
        })
}

pub struct PartResult {
    pub out: Vec<u8>,
    pub words: u64,
    pub bytes: u64,
    pub rogue: Option<Line>,
    pub rogue_has_nl: bool,
    pub adg: Option<(Vec<Line>, Vec<Line>, u64)>,
}

#[derive(Clone, Copy, PartialEq)]
pub enum Format {
    Raw,
    Hosts,
    Adguard,
}

/// BusyBox `wc -w` (VERIFIED in openwrt/rootfs 25.12.6, busybox 1.37): words are separated by ASCII white space
/// (space, \t, \n, \v, \f, \r); a run without a single printable ASCII character (0x21..0x7e) is not a word.
pub fn wc_words(b: &[u8]) -> u64 {
    b.split(|&c| is_ws(c)).filter(|w| w.iter().any(|&c| (0x21..=0x7e).contains(&c))).count() as u64
}

pub fn run(input: &[u8], fmt: Format, ipv4: bool) -> PartResult {
    let san = sanitize(input);
    let mut adg = None;
    let conv = match fmt {
        Format::Raw => san,
        Format::Hosts => conv_hosts(&san),
        Format::Adguard => {
            let o = conv_adguard(&san);
            adg = Some((o.allow, o.imp, o.skipped));
            o.block
        }
    };
    let bytes_out = join_lines(&conv);
    let words = wc_words(&bytes_out);
    let bytes = bytes_out.len() as u64;
    let lowered = if ipv4 { conv } else { Lines { v: conv.v.iter().map(|l| l.to_ascii_lowercase()).collect(), last_nl: conv.last_nl } };
    let rpos = lowered.v.iter().position(|l| if ipv4 { !valid_ipv4(l) } else { !valid_entry(l) });
    let rogue = rpos.map(|i| lowered.v[i].clone());
    let rogue_has_nl = rpos.map_or(true, |i| i + 1 < lowered.v.len() || lowered.last_nl);
    PartResult { out: join_lines(&lowered), words, bytes, rogue, rogue_has_nl, adg }
}

#[allow(dead_code)]
fn _unused(_: HashMap<u8, u8>) {}
