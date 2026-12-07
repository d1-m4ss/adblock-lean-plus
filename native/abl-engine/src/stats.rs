//! Statistics inside the filter: hourly counters, top lists, a ring of recent queries, upstream answer times.
//! Output formats are the ones of `abl-stats.sh summary|page` (the LuCI pages stay unchanged).
use std::collections::{HashMap, VecDeque};
use std::net::IpAddr;
use std::sync::Mutex;

pub const RING_MAX: usize = 20_000; // recent queries kept in RAM (log mode)
const RING_BYTES: usize = 2 * 1024 * 1024; // ... and at most this many bytes of names
// what one record costs besides its name: the record itself and the allocator's share of the name's heap block
const REC_COST: usize = std::mem::size_of::<Rec>() + 16;
const NAMES_NOW: usize = 5_000; // distinct names per hour while it is the current hour
const KEEP_B: usize = 50; // a closed hour keeps its busiest names and clients, like abl-stats
const KEEP_C: usize = 10;
const HOURS: usize = 24;
pub const PAGE_ROWS: usize = 50;

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Res {
    Blocked,
    Cached,
    Forwarded,
}

impl Res {
    fn ch(self) -> char {
        match self {
            Res::Blocked => 'b',
            Res::Cached => 'c',
            Res::Forwarded => 'f',
        }
    }
}

#[derive(Default, Clone)]
struct Hour {
    t: u64, // hour start, epoch
    total: u64,
    blocked: u64,
    cached: u64,
    forwarded: u64,
    top_b: HashMap<String, u64>,
    top_a: HashMap<String, u64>, // allowed names (answered from the cache or an upstream)
    top_c: HashMap<String, u64>, // clients
    loc_us: u64, // time to the answers the filter gave itself (block, cache): sum in microseconds ...
    loc_n: u64, // ... and their number
}

struct Rec {
    t: u64,
    client: Option<IpAddr>,
    qtype: u16,
    res: Res,
    name: String,
    list: Option<std::sync::Arc<str>>, // the list that blocked it, taken at that moment (a later index may number its lists otherwise)
}

#[derive(Default)]
struct Up {
    ms: u64,
    sent: u64,
    failed: u64,
    seen: u64,
}

struct Inner {
    hours: VecDeque<Hour>, // oldest first, the last one is the current hour
    ring: VecDeque<Rec>,
    ring_bytes: usize,
    log: bool,
    ups: Vec<(String, Up)>,
    up_hist: VecDeque<(u64, u64)>, // (hour, mean ms) of all upstreams
    up_h: Vec<VecDeque<(u64, u64, u64, u64)>>, // per upstream: (hour, sum of ms, number of answers, failed attempts)
}

pub struct Stats(Mutex<Inner>);

/// bytes outside 0x21..0x7e become \DDD: a name can carry anything, and the output is line and tab based
pub fn esc(b: &[u8]) -> String {
    let mut o = String::with_capacity(b.len());
    for &c in b {
        if (0x21..=0x7e).contains(&c) && c != b'\\' {
            o.push(c as char);
        } else {
            o += &format!("\\{:03}", c);
        }
    }
    o
}

fn keep_top(m: &mut HashMap<String, u64>, n: usize) {
    if m.len() <= n {
        return;
    }
    let mut v: Vec<(String, u64)> = m.drain().collect();
    v.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
    v.truncate(n);
    m.extend(v);
}

pub fn qtype_name(t: u16) -> String {
    match t {
        1 => "A".into(),
        28 => "AAAA".into(),
        5 => "CNAME".into(),
        15 => "MX".into(),
        16 => "TXT".into(),
        12 => "PTR".into(),
        2 => "NS".into(),
        6 => "SOA".into(),
        33 => "SRV".into(),
        65 => "HTTPS".into(),
        64 => "SVCB".into(),
        255 => "ANY".into(),
        257 => "CAA".into(),
        43 => "DS".into(),
        48 => "DNSKEY".into(),
        46 => "RRSIG".into(),
        47 => "NSEC".into(),
        35 => "NAPTR".into(),
        52 => "TLSA".into(),
        n => format!("TYPE{}", n),
    }
}

impl Stats {
    pub fn new(log: bool, upstreams: &[String]) -> Stats {
        Stats(Mutex::new(Inner { hours: VecDeque::new(), ring: VecDeque::new(), ring_bytes: 0, log, ups: upstreams.iter().map(|s| (s.clone(), Up::default())).collect(), up_hist: VecDeque::new(), up_h: upstreams.iter().map(|_| VecDeque::new()).collect() }))
    }

    pub fn record(&self, now: u64, client: Option<IpAddr>, qtype: u16, name: &[u8], res: Res) {
        self.record_l(now, client, qtype, name, res, None)
    }

    pub fn record_l(&self, now: u64, client: Option<IpAddr>, qtype: u16, name: &[u8], res: Res, list: Option<std::sync::Arc<str>>) {
        // the update's own check that the filter blocks: not a query of anyone's
        if name.ends_with(b"-nat-adblocklean-test.totallybogus") {
            return;
        }
        let Ok(mut s) = self.0.lock() else { return };
        let h = now / 3600 * 3600;
        if s.hours.back().map_or(true, |x| x.t != h) {
            if let Some(last) = s.hours.back_mut() {
                keep_top(&mut last.top_b, KEEP_B);
                keep_top(&mut last.top_a, KEEP_B);
                keep_top(&mut last.top_c, KEEP_C);
            }
            s.hours.push_back(Hour { t: h, ..Default::default() });
            while s.hours.len() > HOURS + 1 {
                s.hours.pop_front();
            }
        }
        let name = esc(name);
        let cur = s.hours.back_mut().unwrap();
        cur.total += 1;
        match res {
            Res::Blocked => {
                cur.blocked += 1;
                if cur.top_b.len() < NAMES_NOW || cur.top_b.contains_key(&name) {
                    *cur.top_b.entry(name.clone()).or_insert(0) += 1;
                }
            }
            Res::Cached | Res::Forwarded => {
                if res == Res::Cached { cur.cached += 1 } else { cur.forwarded += 1 }
                if cur.top_a.len() < NAMES_NOW || cur.top_a.contains_key(&name) {
                    *cur.top_a.entry(name.clone()).or_insert(0) += 1;
                }
            }
        }
        if let Some(c) = client {
            let k = c.to_string();
            if cur.top_c.len() < NAMES_NOW || cur.top_c.contains_key(&k) {
                *cur.top_c.entry(k).or_insert(0) += 1;
            }
        }
        if s.log {
            while s.ring.len() >= RING_MAX || s.ring_bytes > RING_BYTES {
                match s.ring.pop_front() {
                    Some(r) => s.ring_bytes -= r.name.len() + REC_COST,
                    None => break,
                }
            }
            s.ring_bytes += name.len() + REC_COST;
            s.ring.push_back(Rec { t: now, client, qtype, res, name, list });
        }
    }

    /// the time the filter took to answer by itself (block or cache), microseconds
    pub fn local(&self, now: u64, us: u64) {
        let Ok(mut s) = self.0.lock() else { return };
        if let Some(h) = s.hours.back_mut().filter(|h| h.t == now / 3600 * 3600) {
            h.loc_us += us;
            h.loc_n += 1;
        }
    }

    /// the answer time of an upstream (ms, 0 = failed attempt)
    pub fn upstream(&self, idx: usize, ms: Option<u64>, now: u64) {
        let Ok(mut s) = self.0.lock() else { return };
        if let Some(v) = s.up_h.get_mut(idx) {
            let h = now / 3600 * 3600;
            if v.back().map_or(true, |l| l.0 != h) {
                v.push_back((h, 0, 0, 0));
                while v.len() > HOURS {
                    v.pop_front();
                }
            }
            if let Some(l) = v.back_mut() {
                match ms {
                    Some(m) => {
                        l.1 += m;
                        l.2 += 1;
                    }
                    None => l.3 += 1,
                }
            }
        }
        let Some((_, u)) = s.ups.get_mut(idx) else { return };
        u.sent += 1;
        match ms {
            Some(m) => {
                u.ms = if u.seen == 0 { m } else { (u.ms * 7 + m) / 8 };
                u.seen = now;
            }
            None => u.failed += 1,
        }
        let h = now / 3600 * 3600;
        let (sum, n) = s.ups.iter().filter(|(_, u)| u.seen > 0).fold((0u64, 0u64), |a, (_, u)| (a.0 + u.ms, a.1 + 1));
        if n > 0 {
            let mean = sum / n;
            match s.up_hist.back_mut() {
                Some(l) if l.0 == h => l.1 = (l.1 + mean) / 2,
                _ => {
                    s.up_hist.push_back((h, mean));
                    while s.up_hist.len() > HOURS {
                        s.up_hist.pop_front();
                    }
                }
            }
        }
    }

    /// `abl-stats.sh summary` format; `names`: client address -> host name (DHCP leases)
    pub fn summary(&self, now: u64, host: &dyn Fn(&str) -> Option<String>) -> String {
        let Ok(s) = self.0.lock() else { return String::new() };
        let since = (now / 3600 - 23) * 3600;
        let mut out = String::new();
        let mut b: HashMap<&str, u64> = HashMap::new();
        let mut c: HashMap<&str, u64> = HashMap::new();
        let mut a: HashMap<&str, u64> = HashMap::new();
        let (mut lus, mut ln) = (0u64, 0u64);
        for h in s.hours.iter().filter(|h| h.t >= since) {
            lus += h.loc_us;
            ln += h.loc_n;
            out += &format!("hour {} {} {} {} {}\n", h.t, h.total, h.blocked, h.cached, h.forwarded);
            for (k, v) in &h.top_b {
                *b.entry(k).or_insert(0) += v;
            }
            for (k, v) in &h.top_c {
                *c.entry(k).or_insert(0) += v;
            }
            for (k, v) in &h.top_a {
                *a.entry(k).or_insert(0) += v;
            }
        }
        let top = |m: HashMap<&str, u64>, n: usize| -> Vec<(u64, String)> {
            let mut v: Vec<(u64, String)> = m.into_iter().map(|(k, c)| (c, k.to_string())).collect();
            v.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
            v.truncate(n);
            v
        };
        for (n, name) in top(b, 10) {
            out += &format!("top_blocked {} {}\n", n, name);
        }
        for (n, name) in top(a, 10) {
            out += &format!("top_allowed {} {}\n", n, name);
        }
        for (n, addr) in top(c, 5) {
            out += &format!("top_client {} {} {}\n", n, addr, host(&addr).map(|h| esc(h.as_bytes())).unwrap_or_else(|| "-".into()));
        }
        let mut last = 0;
        for (name, u) in &s.ups {
            if u.seen > 0 {
                out += &format!("upstream {} {} {} {}\n", name, u.ms, u.sent, u.failed);
                last = last.max(u.seen);
            }
        }
        if last > 0 {
            out += &format!("upstream_age {}\n", now.saturating_sub(last));
        }
        for (h, ms) in s.up_hist.iter().filter(|(h, _)| *h >= since) {
            out += &format!("upstream_hour {} {}\n", h, ms);
        }
        // the hourly mean of each upstream (the line above is all of them together)
        for ((name, _), v) in s.ups.iter().zip(s.up_h.iter()) {
            // mean answer time (0 when every attempt of the hour failed) and the failed attempts
            for (h, sum, n, f) in v.iter().filter(|(h, _, n, f)| *h >= since && (*n > 0 || *f > 0)) {
                // at least 1 ms when there were answers: 0 means "all failed" to the page (an upstream on the LAN answers in < 1 ms)
                out += &format!("upstream_hourly {} {} {} {}\n", name, h, if *n > 0 { ((sum + n / 2) / n).max(1) } else { 0 }, f);
            }
        }
        if ln > 0 {
            out += &format!("local_us {} {}\n", lus / ln, ln);
        }
        out
    }

    /// `abl-stats.sh page <all|blocked|allowed> <n> [search]`: 50 rows newest first, then "more 0|1"
    pub fn page(&self, filter: &str, page: usize, search: &str, host: &dyn Fn(&str) -> Option<String>) -> Result<String, String> {
        self.page_since(filter, page, search, 0, host)
    }

    /// as `page`, only records from `since` (epoch) on; the text ends with "span <oldest record> <records kept>" (when there are
    /// any: what time the whole log covers) and "more 0|1"
    pub fn page_since(&self, filter: &str, page: usize, search: &str, since: u64, host: &dyn Fn(&str) -> Option<String>) -> Result<String, String> {
        if !matches!(filter, "all" | "blocked" | "allowed") {
            return Err("filter: all, blocked or allowed".into());
        }
        if !search.bytes().all(|c| c.is_ascii_alphanumeric() || b"._:-".contains(&c)) {
            return Err("search: letters, digits and . _ : - only".into());
        }
        let q = search.to_lowercase();
        let Ok(s) = self.0.lock() else { return Ok("more 0\n".into()) };
        let (from, to) = (page * PAGE_ROWS, page * PAGE_ROWS + PAGE_ROWS);
        let mut got = 0usize;
        let mut out = String::new();
        let mut more = false;
        for r in s.ring.iter().rev() {
            // newest first: the rest is older
            if r.t < since {
                break;
            }
            let ok = match filter {
                "all" => true,
                "blocked" => r.res == Res::Blocked,
                _ => r.res != Res::Blocked,
            };
            if !ok {
                continue;
            }
            let addr = r.client.map(|c| c.to_string()).unwrap_or_else(|| "-".into());
            let hn = host(&addr).map(|h| esc(h.as_bytes()));
            if !q.is_empty() && !(r.name.to_lowercase().contains(&q) || addr.contains(&q) || hn.as_deref().map_or(false, |h| h.to_lowercase().contains(&q))) {
                continue;
            }
            if got >= to {
                more = true;
                break;
            }
            if got >= from {
                // the list name as it is (the build keeps control characters out of it); a tab would shift the columns
                let ln = r.list.as_deref().map(|n| n.replace(['\t', '\n'], " ")).unwrap_or_else(|| "-".into());
                // the root name is empty: "." keeps the columns apart (the reader splits on runs of tabs)
                let nm = if r.name.is_empty() { "." } else { r.name.as_str() };
                out += &format!("{}\t{}\t{}\t{}\t{}\t{}\t{}\n", r.t, addr, hn.unwrap_or_else(|| "-".into()), qtype_name(r.qtype), r.res.ch(), nm, ln);
            }
            got += 1;
        }
        if let Some(first) = s.ring.front() {
            out += &format!("span {} {}\n", first.t, s.ring.len());
        }
        out += &format!("more {}\n", more as u8);
        Ok(out)
    }

    /// (bytes of RAM in use for the ring, first record time, hours kept)
    pub fn usage(&self) -> (usize, u64, usize) {
        let Ok(s) = self.0.lock() else { return (0, 0, 0) };
        (s.ring_bytes, s.hours.front().map_or(0, |h| h.t), s.hours.len())
    }

    /// dump for a restart: counters and top lists survive a SIGTERM in /tmp (the ring is not kept). One line per hour
    /// ("t total blocked cached forwarded"), followed by its busiest names and clients ("b|a|c name count").
    pub fn dump_hours(&self) -> String {
        let Ok(s) = self.0.lock() else { return String::new() };
        let mut o = String::new();
        for h in &s.hours {
            o += &format!("{} {} {} {} {}\n", h.t, h.total, h.blocked, h.cached, h.forwarded);
            for (tag, map, n) in [("b", &h.top_b, KEEP_B), ("a", &h.top_a, KEEP_B), ("c", &h.top_c, KEEP_C)] {
                let mut top = map.clone();
                keep_top(&mut top, n);
                for (name, count) in &top {
                    // the root name is empty: written as "."
                    o += &format!("{} {} {}\n", tag, if name.is_empty() { "." } else { name }, count);
                }
            }
        }
        o
    }
    /// the dump with the time it was written ("# <epoch>" first); load refuses one older than an hour
    pub fn dump_state(&self, now: u64) -> String {
        format!("# {}\n{}", now, self.dump_hours())
    }
    pub fn load_state(&self, text: &str, now: u64) {
        let mut it = text.splitn(2, '\n');
        let at: u64 = it.next().and_then(|l| l.strip_prefix("# ")).and_then(|x| x.parse().ok()).unwrap_or(0);
        if at == 0 || now.saturating_sub(at) > 3600 {
            return;
        }
        self.load_hours(it.next().unwrap_or(""), now);
    }
    pub fn load_hours(&self, text: &str, now: u64) {
        let Ok(mut s) = self.0.lock() else { return };
        let mut taken = false; // top lines belong to the hour line before them
        for l in text.lines() {
            let f: Vec<&str> = l.split(' ').collect();
            if f.len() == 3 && matches!(f[0], "b" | "a" | "c") {
                if let (true, Ok(count), Some(h)) = (taken, f[2].parse::<u64>(), s.hours.back_mut()) {
                    let map = match f[0] {
                        "b" => &mut h.top_b,
                        "a" => &mut h.top_a,
                        _ => &mut h.top_c,
                    };
                    map.insert(if f[1] == "." { String::new() } else { f[1].to_string() }, count);
                }
                continue;
            }
            let v: Vec<u64> = f.iter().filter_map(|x| x.parse().ok()).collect();
            taken = v.len() == 5 && v[0] + 25 * 3600 > now && s.hours.back().map_or(true, |x| x.t < v[0]);
            if taken {
                s.hours.push_back(Hour { t: v[0], total: v[1], blocked: v[2], cached: v[3], forwarded: v[4], ..Default::default() });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn nohost(_: &str) -> Option<String> {
        None
    }
    fn ip(s: &str) -> Option<IpAddr> {
        Some(s.parse().unwrap())
    }
    #[test]
    fn summary_has_the_script_format() {
        let st = Stats::new(true, &["127.0.0.1#5053".into()]);
        let t0 = 1_796_400_000u64 / 3600 * 3600;
        for i in 0..5 {
            st.record(t0 + i, ip("10.0.0.5"), 1, b"ads.example.com", Res::Blocked);
        }
        st.record(t0 + 9, ip("10.0.0.6"), 28, b"ok.example.org", Res::Forwarded);
        st.record(t0 + 3700, ip("10.0.0.5"), 1, b"ok.example.org", Res::Cached);
        st.local(t0 + 3700, 150);
        st.local(t0 + 3700, 250);
        st.upstream(0, Some(21), t0 + 3700);
        st.upstream(0, Some(31), t0 + 3710);
        st.upstream(0, None, t0 + 3701);
        let s = st.summary(t0 + 3800, &|a| if a == "10.0.0.5" { Some("laptop".into()) } else { None });
        let l: Vec<&str> = s.lines().collect();
        assert_eq!(l[0], format!("hour {} 6 5 0 1", t0));
        assert_eq!(l[1], format!("hour {} 1 0 1 0", t0 + 3600));
        assert!(l.contains(&"top_blocked 5 ads.example.com"));
        assert!(l.contains(&"top_allowed 2 ok.example.org"));
        assert!(l.contains(&"top_client 6 10.0.0.5 laptop"));
        assert!(l.contains(&"top_client 1 10.0.0.6 -"));
        assert!(l.iter().any(|x| x.starts_with("upstream 127.0.0.1#5053 ")));
        assert!(l.contains(&format!("upstream_hourly 127.0.0.1#5053 {} 26 1", t0 + 3600).as_str()));
        assert!(l.contains(&"local_us 200 2"));
        assert!(l.contains(&"upstream_age 90"));
        assert!(l.iter().any(|x| x.starts_with("upstream_hour ")));
    }
    #[test]
    fn page_is_newest_first_with_more_flag_and_search() {
        let st = Stats::new(true, &[]);
        for i in 0..120u64 {
            let r = if i % 3 == 0 { Res::Blocked } else { Res::Forwarded };
            st.record(1_796_400_000 + i, ip("10.0.0.5"), 1, format!("n{}.example", i).as_bytes(), r);
        }
        let h = |a: &str| if a == "10.0.0.5" { Some("Laptop".to_string()) } else { None };
        let p0 = st.page("all", 0, "", &h).unwrap();
        let l: Vec<&str> = p0.lines().collect();
        assert_eq!(l.len(), 52);
        assert!(l[0].ends_with("\tn119.example\t-") && l[49].ends_with("\tn70.example\t-") && l[50] == "span 1796400000 120" && l[51] == "more 1");
        assert_eq!(l[0].split('\t').collect::<Vec<_>>()[1..5], ["10.0.0.5", "Laptop", "A", "f"]);
        let p2 = st.page("all", 2, "", &h).unwrap();
        assert!(p2.ends_with("n0.example\t-\nspan 1796400000 120\nmore 0\n") && p2.lines().count() == 22);
        let b = st.page("blocked", 0, "", &h).unwrap();
        assert_eq!(b.lines().count(), 42); // 40 blocked + span + more
        assert!(b.ends_with("more 0\n"));
        assert_eq!(st.page("all", 0, "LAPTOP", &h).unwrap().lines().count(), 52);
        // only the last 10 seconds: 1796400110..119, newest first; the span still tells the whole log
        let t = st.page_since("all", 0, "", 1_796_400_110, &h).unwrap();
        let tl: Vec<&str> = t.lines().collect();
        assert_eq!((tl.len(), tl[9].ends_with("\tn110.example\t-"), tl[10], tl[11]), (12, true, "span 1796400000 120", "more 0"));
        assert_eq!(st.page_since("blocked", 0, "", 1_796_400_119, &h).unwrap(), "span 1796400000 120\nmore 0\n");
        assert!(st.page("all", 0, "n11", &h).unwrap().lines().next().unwrap().ends_with("n119.example\t-"));
        assert!(st.page("x", 0, "", &h).is_err() && st.page("all", 0, "a b", &h).is_err());
    }
    #[test]
    fn counts_mode_keeps_no_ring_and_hours_survive_a_dump() {
        let st = Stats::new(false, &[]);
        st.record(1_796_400_000, None, 1, b"a.example", Res::Blocked);
        assert_eq!(st.page("all", 0, "", &nohost).unwrap(), "more 0\n");
        let d = st.dump_hours();
        let st2 = Stats::new(false, &[]);
        st2.load_hours(&d, 1_796_400_100);
        assert!(st2.summary(1_796_400_100, &nohost).starts_with(&format!("hour {} 1 1 0 0\n", 1_796_400_000u64 / 3600 * 3600)));
        let st3 = Stats::new(false, &[]);
        st3.load_hours(&d, 1_796_400_100 + 30 * 3600);
        assert_eq!(st3.summary(1_796_400_100 + 30 * 3600, &nohost), "");
    }

    #[test]
    fn control_bytes_in_names_cannot_forge_lines() {
        let st = Stats::new(true, &[]);
        let t0 = 1_796_400_000u64;
        st.record(t0, None, 1, b"a\nhour 1796396400 888888 888888 0 0\tx", Res::Blocked);
        let s = st.summary(t0, &nohost);
        assert!(s.lines().all(|l| l.starts_with("hour ") || l.starts_with("top_") || l.starts_with("upstream")));
        assert_eq!(s.lines().filter(|l| l.starts_with("hour ")).count(), 1);
        assert!(s.contains("a\\010hour\\032") || s.contains("\\010"), "{}", s);
        let p = st.page("all", 0, "", &nohost).unwrap();
        assert_eq!(p.lines().count(), 3);
        assert_eq!(p.lines().next().unwrap().split('\t').count(), 7);
    }
    #[test]
    fn memory_stays_bounded() {
        let st = Stats::new(true, &[]);
        let t0 = 1_796_400_000u64 / 3600 * 3600;
        for h in 0..30u64 {
            for i in 0..6000u64 {
                st.record(t0 + h * 3600 + (i % 3000), ip("10.0.0.1"), 1, format!("n{}-{}.example.com", h, i).as_bytes(), Res::Blocked);
            }
        }
        let (bytes, _, hours) = st.usage();
        assert!(bytes <= RING_BYTES + 200 && hours <= 25);
        let s = st.0.lock().unwrap();
        assert!(s.hours.iter().rev().skip(1).all(|h| h.top_b.len() <= KEEP_B), "closed hours keep their top names only");
        assert!(s.hours.back().unwrap().top_b.len() <= NAMES_NOW);
    }
    #[test]
    fn top_lists_survive_a_restart_and_the_own_check_is_not_counted() {
        let t = 1_796_400_000;
        let st = Stats::new(false, &[]);
        let c: Option<IpAddr> = "10.0.0.7".parse().ok();
        st.record(t, c, 1, b"ads.example", Res::Blocked);
        st.record(t, c, 1, b"ok.example", Res::Forwarded);
        st.record(t, c, 1, b"01-nat-adblocklean-test.totallybogus", Res::Blocked);
        let a = Stats::new(false, &[]);
        a.load_state(&st.dump_state(t + 10), t + 20);
        let s = a.summary(t + 20, &nohost);
        assert_eq!(s, st.summary(t + 20, &nohost));
        assert!(s.contains("ads.example") && s.contains("ok.example") && s.contains("10.0.0.7"), "{}", s);
        assert!(!s.contains("totallybogus"), "{}", s);
    }

    #[test]
    fn state_file_older_than_an_hour_is_ignored() {
        let st = Stats::new(false, &[]);
        st.record(1_796_400_000, None, 1, b"a.example", Res::Blocked);
        let d = st.dump_state(1_796_400_100);
        let a = Stats::new(false, &[]);
        a.load_state(&d, 1_796_400_100 + 1800);
        assert!(!a.summary(1_796_400_100 + 1800, &nohost).is_empty());
        let b = Stats::new(false, &[]);
        b.load_state(&d, 1_796_400_100 + 7200);
        assert!(b.summary(1_796_400_100 + 7200, &nohost).is_empty());
    }
}
