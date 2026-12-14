//! `abl-engine serve`: DNS filter between dnsmasq and the DoH proxies (scheme B1, see native-poc/CONTRACT.md).
//! std only: UDP worker threads + one thread per TCP connection (bounded), a response cache, EWMA upstream choice,
//! index hot reload by file change. The blocklist is checked before the cache, so a new index applies at once.
use crate::dns::{self, Query};
use crate::index;
use crate::stats::{Res, Stats};
use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, UdpSocket};
use crate::atomic64::AtomicU64;
use std::sync::atomic::{AtomicU16, AtomicUsize, Ordering::Relaxed};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime};

#[derive(Default)]
pub struct Config {
    pub listen: String,
    pub index: String,
    pub upstreams: Vec<SocketAddr>,
    pub cache_size: usize,
    pub test_domain: Option<String>,
    pub workers: usize,
    pub stats: Option<String>, // None: off, "counts" or "log"
    pub control: Option<String>, // unix socket for `abl-engine stats`
    pub state: String, // hourly counters survive a SIGTERM here
    pub leases: String, // dnsmasq leases file: client names
    pub pause_file: String, // exists (made by root): the filter forwards everything, also after a restart; empty: none
    pub marker: String, // "opening an index" marker (tmpfs); empty: none
}

pub struct Idx {
    pub flags: u32,
    pub keys: Vec<u64>,
    pub sum: u64, // checksum of the file this index came from (0: none)
    pub src: Option<Src>, // which list each key came from (companion file `<index>.src`); not in RAM, one byte is read per blocked query
}

pub struct Src {
    file: std::fs::File,
    off: u64,
    pub names: Vec<Arc<str>>,
}

impl Src {
    /// list number (1-based into `names`) of the key at `pos`; 0: unknown
    fn number(&self, pos: usize) -> u8 {
        use std::os::unix::fs::FileExt;
        let mut b = [0u8; 1];
        match self.file.read_at(&mut b, self.off + pos as u64) {
            Ok(1) => b[0],
            _ => 0,
        }
    }
}

#[derive(PartialEq, Debug)]
pub enum Verdict {
    Block,
    Allow, // listed exception
    Unlisted,
}

impl Idx {
    /// longest listed suffix wins; a block entry wins a tie with an exception
    pub fn verdict(&self, name: &[u8]) -> Verdict {
        self.lookup(name).0
    }

    /// the number of the list that blocked `name` (see `Src`); 0: none or unknown
    pub fn list_of(&self, pos: Option<usize>) -> u8 {
        match (&self.src, pos) {
            (Some(s), Some(p)) => s.number(p),
            _ => 0,
        }
    }

    pub fn list_name(&self, n: u8) -> Option<Arc<str>> {
        self.src.as_ref()?.names.get((n as usize).checked_sub(1)?).cloned()
    }

    /// verdict and, for a block, the position of the key that matched
    pub fn lookup(&self, name: &[u8]) -> (Verdict, Option<usize>) {
        let mut start = 0;
        loop {
            let suf = &name[start..];
            let k = index::key(suf);
            if let Ok(p) = self.keys.binary_search(&k) {
                return (Verdict::Block, Some(p));
            }
            // `*.d` blocks the strict subdomains of d only, never d itself
            let mut wk = 0;
            if start > 0 && self.flags & index::FLAG_WILDCARD != 0 {
                // a name has at most 253 bytes: no allocation per query
                let mut w = [0u8; 260];
                let n = suf.len().min(255);
                w[0] = b'*';
                w[1] = b'.';
                w[2..2 + n].copy_from_slice(&suf[..n]);
                wk = index::key(&w[..2 + n]);
                if let Ok(p) = self.keys.binary_search(&wk) {
                    return (Verdict::Block, Some(p));
                }
            }
            // an exception `*.d` (server=/*.d/#) allows the strict subdomains of d, like a block `*.d` blocks them
            if self.keys.binary_search(&(k | 1)).is_ok() || (wk != 0 && self.keys.binary_search(&(wk | 1)).is_ok()) {
                return (Verdict::Allow, None);
            }
            match suf.iter().position(|&c| c == b'.') {
                Some(p) => start += p + 1,
                None => break,
            }
        }
        if self.flags & index::FLAG_WHITELIST != 0 {
            (Verdict::Block, None)
        } else {
            (Verdict::Unlisted, None)
        }
    }
}

struct Upstream {
    addr: SocketAddr,
    ewma_us: AtomicU64,
}

#[derive(Default)]
pub struct Counters {
    pub total: AtomicU64,
    pub blocked: AtomicU64,
    pub cached: AtomicU64,
    pub forwarded: AtomicU64,
    pub failed: AtomicU64,
    pub malformed: AtomicU64,
    pub not_ready: AtomicU64,
}

type CKey = (Vec<u8>, u16, u16, bool, bool, bool); // qname, qtype, qclass, DO, CD, client had EDNS

struct CacheEnt {
    resp: Vec<u8>,
    at: Instant,
    ttl: u32,
    offs: Vec<usize>,
}

const CACHE_MAX_BYTES: usize = 6 * 1024 * 1024;
const CACHE_MAX_ENTRY: usize = 4096;

struct Cache {
    map: HashMap<CKey, CacheEnt>,
    order: VecDeque<CKey>,
    cap: usize,
    bytes: usize,
}

pub struct State {
    cfg: Config,
    idx: RwLock<Option<Arc<Idx>>>, // None: no valid index yet ("not ready"): every query gets SERVFAIL (fail mode closed)
    ups: Vec<Upstream>,
    cache: Mutex<Cache>,
    pub ctr: Counters,
    tcp_conns: AtomicUsize,
    paused: std::sync::atomic::AtomicBool, // `pause`: everything is forwarded; `reload` (a new index) ends it
    stats: Option<Stats>,
    index_note: Mutex<&'static str>, // current | prev | empty
    reload_lock: Mutex<()>, // one index load at a time (the poll thread and `reload`)
    seen: Mutex<Option<(SystemTime, u64)>>, // (mtime, size) of the index file that was last looked at
    pending: Mutex<HashMap<u16, Pending>>,
    next_id: AtomicU16,
    seen_names: Mutex<crate::names::Memory>, // what the neighbour table showed, for the device names
    up_sock: UdpSocket, // one socket for all UDP upstream traffic; replies are matched by our own id
}

/// A UDP query waiting for an upstream answer. No thread waits for it: the reader and timer threads finish it.
struct Pending {
    client: SocketAddr,
    sock: Arc<UdpSocket>,
    pkt: Vec<u8>, // header + question of the client's packet (id and question case go back into the answer)
    q: Query,
    uq: Vec<u8>, // upstream query, id already ours
    cur: usize,
    tried: Vec<usize>, // an answer from any of them is accepted
    asked_at: Vec<Instant>, // when each of `tried` was asked
    timed_out: Vec<usize>, // penalised only if another upstream answers quickly enough; a slow name is nobody's fault
    bad_from: Vec<usize>, // answered SERVFAIL/REFUSED; penalised only if another upstream gave a good answer
    attempt: u32,
    waiting: bool, // every upstream was tried: wait for late answers until the total deadline
    sent: Instant,
    started: Instant,
    last_bad: Option<Vec<u8>>,
}

enum Why {
    Timeout,
    Bad(Vec<u8>),
    SendFail,
}
enum Step {
    Nothing,
    Send(u16, usize, Vec<u8>),
    Done(Pending),
}

const TOTAL_MS: u64 = 4000;
const PENDING_MAX: usize = 8192;
/// per-attempt wait before the next upstream is tried too: 4 x its average answer time, 0.8 .. 2 s
fn attempt_ms(ewma_us: u64) -> u64 {
    (ewma_us / 250).clamp(800, 2000)
}

pub fn now_secs() -> u64 {
    SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// The index at start (Н2): the current one, else `.prev`, else an empty one (DNS without blocking, with a warning).
/// A marker file (tmpfs) says what was being opened when a start died: `opening` (the current index), `opening-prev`
/// (the previous one). After a crash the suspect file is skipped (`skip-current`, `skip-all`) until a new index file
/// loads (hot reload removes the marker). SIGTERM does not leave a marker: the handler only sets a flag.
fn open_index(cfg: &Config) -> (Idx, Option<(SystemTime, u64)>, &'static str) {
    let seen = mtime(&cfg.index);
    let m = &cfg.marker;
    let me = sig(&cfg.index);
    let put = |v: &str| {
        if !m.is_empty() {
            let _ = std::fs::write(m, format!("{} {}", v, me));
        }
    };
    let del = || {
        if !m.is_empty() {
            let _ = std::fs::remove_file(m);
        }
    };
    let raw = if m.is_empty() { String::new() } else { std::fs::read_to_string(m).unwrap_or_default() };
    // the marker names the file it is about (mtime and size): a file written since is a new file and gets its chance
    let mut w = raw.trim().splitn(2, ' ');
    let (st_word, st_sig) = (w.next().unwrap_or(""), w.next().unwrap_or(""));
    let state = if st_sig == me { st_word.to_string() } else { String::new() };
    let (skip_cur, skip_prev) = match state.trim() {
        "" => (false, false),
        "opening" | "skip-current" => (true, false),
        _ => (true, true), // opening-prev, skip-all
    };
    if skip_cur {
        eprintln!("abl-engine serve: a start died or failed on {} ({}): skipping it", cfg.index, state.trim());
    } else {
        put("opening");
        let r = load_index(&cfg.index);
        del();
        match r {
            Ok(i) => return (i, seen, "current"),
            Err(e) => eprintln!("abl-engine serve: index {}: {}", cfg.index, e),
        }
    }
    if !skip_prev {
        put("opening-prev");
        let r = load_index(&format!("{}.prev", cfg.index));
        match r {
            Ok(i) => {
                eprintln!("abl-engine serve: using {}.prev", cfg.index);
                if skip_cur {
                    put("skip-current");
                } else {
                    del();
                }
                return (i, seen, "prev");
            }
            Err(e) => {
                eprintln!("abl-engine serve: {}.prev: {}", cfg.index, e);
                if skip_cur {
                    put("skip-current");
                } else {
                    del();
                }
            }
        }
    } else {
        put("skip-all");
    }
    eprintln!("abl-engine serve: WARNING no usable index: starting with an EMPTY index, nothing is blocked until a valid one appears");
    (Idx { flags: 0, keys: vec![], sum: 0, src: None }, seen, "empty")
}

/// mtime (seconds) and size of a file: what a marker is about
fn sig(path: &str) -> String {
    match std::fs::metadata(path) {
        Ok(md) => format!("{}-{}", md.modified().ok().and_then(|t| t.duration_since(SystemTime::UNIX_EPOCH).ok()).map_or(0, |d| d.as_nanos()), md.len()),
        Err(_) => "none".into(),
    }
}

pub fn load_index(path: &str) -> Result<Idx, String> {
    let (flags, sum, keys) = index::read_sum(path)?;
    let src = index::open_src(&format!("{}.src", path), sum, keys.len()).map(|(file, off, names)| Src {
        file,
        off,
        names: names.into_iter().map(|n| Arc::from(n.replace(|c: char| c.is_control(), "?"))).collect(),
    });
    Ok(Idx { flags, keys, sum, src })
}

fn ckey(q: &Query) -> CKey {
    (q.qname.clone(), q.qtype, q.qclass, q.opt.map_or(false, |o| o.ttl & 0x8000 != 0), q.flags & 0x0010 != 0, q.opt.is_some())
}

/// UDP payload the client accepts: 512 without EDNS, else its advertised size (at most 4096)
fn client_limit(q: &Query) -> usize {
    q.opt.map_or(512, |o| (o.udp_size as usize).clamp(512, 4096))
}

impl State {
    pub fn new(cfg: Config) -> Result<Arc<State>, String> {
        let start_paused = !cfg.pause_file.is_empty() && std::path::Path::new(&cfg.pause_file).exists();
        let (idx, seen, note) = open_index(&cfg);
        let ups = cfg.upstreams.iter().map(|a| Upstream { addr: *a, ewma_us: AtomicU64::new(1000) }).collect();
        let cap = cfg.cache_size;
        let stats = cfg.stats.as_ref().map(|m| {
            let st = Stats::new(m == "log", &cfg.upstreams.iter().map(|a| a.to_string().replace(':', "#")).collect::<Vec<_>>());
            if let Ok(t) = std::fs::read_to_string(&cfg.state) {
                st.load_state(&t, now_secs());
                let _ = std::fs::remove_file(&cfg.state); // a later kill -9 must not bring an old dump back
            }
            st
        });
        Ok(Arc::new(State {
            cfg,
            idx: RwLock::new(Some(Arc::new(idx))),
            seen: Mutex::new(seen),
            index_note: Mutex::new(note),
            reload_lock: Mutex::new(()),
            ups,
            cache: Mutex::new(Cache { map: HashMap::new(), order: VecDeque::new(), cap, bytes: 0 }),
            ctr: Counters::default(),
            tcp_conns: AtomicUsize::new(0),
            paused: std::sync::atomic::AtomicBool::new(start_paused),
            stats,
            pending: Mutex::new(HashMap::new()),
            next_id: AtomicU16::new(std::process::id() as u16),
            seen_names: Mutex::new(Default::default()),
            up_sock: UdpSocket::bind("127.0.0.1:0").map_err(|e| e.to_string())?, // upstreams are loopback only
        }))
    }

    fn order(&self) -> Vec<usize> {
        let mut v: Vec<usize> = (0..self.ups.len()).collect();
        v.sort_by_key(|&i| self.ups[i].ewma_us.load(Relaxed));
        v
    }

    /// EWMA of the round trip; a timeout or SERVFAIL/REFUSED adds a penalty that decays by itself
    fn note(&self, i: usize, ok: bool, us: u64, name: &[u8]) {
        let u = &self.ups[i];
        let old = u.ewma_us.load(Relaxed);
        let new = if ok { (old * 7 + us) / 8 } else { (old + 2_000_000).min(10_000_000) };
        u.ewma_us.store(new, Relaxed);
        if let Some(st) = self.stats.as_ref().filter(|_| !crate::stats::own_check(name)) {
            st.upstream(i, if ok { Some(us / 1000) } else { None }, now_secs());
        }
    }

    /// `t0`: when the filter took the query; the time to a local answer (block, cache) is kept for the statistics
    fn rec(&self, q: &Query, res: Res, t0: Instant, list: Option<Arc<str>>) {
        if let Some(st) = self.stats.as_ref().filter(|_| !crate::stats::own_check(&q.qname)) {
            let now = now_secs();
            st.record_l(now, q.client, q.qtype, &q.qname, res, list);
            if res != Res::Forwarded {
                st.local(now, t0.elapsed().as_micros() as u64);
            }
        }
    }

    fn cache_get(&self, q: &Query, pkt: &[u8], tcp: bool) -> Option<Vec<u8>> {
        let key = ckey(q);
        let c = self.cache.lock().ok()?;
        let e = c.map.get(&key)?;
        let age = e.at.elapsed().as_secs() as u32;
        if age >= e.ttl {
            return None;
        }
        let mut r = e.resp.clone();
        for &o in &e.offs {
            let t = u32::from_be_bytes([r[o], r[o + 1], r[o + 2], r[o + 3]]).saturating_sub(age);
            r[o..o + 4].copy_from_slice(&t.to_be_bytes());
        }
        // the client's own question (0x20 case randomisation) and id go into the answer
        r[..2].copy_from_slice(&pkt[..2]);
        r[12..q.qend].copy_from_slice(&pkt[12..q.qend]);
        if !tcp && r.len() > client_limit(q) {
            return Some(dns::truncated(&r, q.qend));
        }
        Some(r)
    }

    /// only answers received over UDP are cached (they fit a UDP datagram), only NOERROR / NXDOMAIN
    fn cache_put(&self, q: &Query, resp: &[u8]) {
        if self.cfg.cache_size == 0 || resp.len() > CACHE_MAX_ENTRY {
            return;
        }
        let Some(info) = dns::response_info(resp) else { return };
        if (info.rcode != 0 && info.rcode != 3) || resp[2] & 0x02 != 0 {
            return;
        }
        let ttl = if info.answers == 0 { info.neg_ttl.unwrap_or(30) } else { info.min_ttl };
        let ttl = ttl.min(3600);
        if ttl == 0 {
            return;
        }
        let key = ckey(q);
        if let Ok(mut c) = self.cache.lock() {
            if let Some(old) = c.map.remove(&key) {
                c.bytes -= old.resp.len();
                c.order.retain(|k| *k != key);
            }
            while c.map.len() >= c.cap || c.bytes + resp.len() > CACHE_MAX_BYTES {
                let Some(old) = c.order.pop_front() else { break };
                if let Some(e) = c.map.remove(&old) {
                    c.bytes -= e.resp.len();
                }
            }
            c.bytes += resp.len();
            c.order.push_back(key.clone());
            c.map.insert(key, CacheEnt { resp: resp.to_vec(), at: Instant::now(), ttl, offs: info.offs });
        }
    }

    /// answers that should make us try the next upstream: SERVFAIL, REFUSED
    fn bad_rcode(r: &[u8]) -> bool {
        matches!(r[3] & 0xf, 2 | 5)
    }

    fn forward_tcp(&self, uq: &[u8], q: &Query) -> Option<Vec<u8>> {
        let mut last_bad: Option<Vec<u8>> = None;
        for i in self.order() {
            let t = Instant::now();
            let r = (|| -> std::io::Result<Vec<u8>> {
                let mut s = TcpStream::connect_timeout(&self.ups[i].addr, Duration::from_millis(1000))?;
                s.set_read_timeout(Some(Duration::from_millis(2500)))?;
                s.set_write_timeout(Some(Duration::from_millis(1000)))?;
                let mut m = (uq.len() as u16).to_be_bytes().to_vec();
                m.extend_from_slice(uq);
                s.write_all(&m)?;
                let mut l = [0u8; 2];
                s.read_exact(&mut l)?;
                let mut r = vec![0u8; u16::from_be_bytes(l) as usize];
                s.read_exact(&mut r)?;
                Ok(r)
            })();
            match r {
                Ok(r) if r.len() >= 12 && r[..2] == uq[..2] && dns::same_question(&r, uq, q.qend) => {
                    if Self::bad_rcode(&r) {
                        self.note(i, false, 0, &q.qname);
                        last_bad = Some(r);
                    } else {
                        self.note(i, true, t.elapsed().as_micros() as u64, &q.qname);
                        return Some(r);
                    }
                }
                _ => self.note(i, false, 0, &q.qname),
            }
        }
        last_bad
    }

    /// Everything up to the upstream: Err(answer) when the filter itself answers, Ok((query, upstream query)) otherwise.
    fn prepare(&self, pkt: &[u8], tcp: bool) -> Result<(Query, Vec<u8>), Option<Vec<u8>>> {
        let t0 = Instant::now();
        self.ctr.total.fetch_add(1, Relaxed);
        let Some(q) = dns::parse_query(pkt) else {
            self.ctr.malformed.fetch_add(1, Relaxed);
            return Err(dns::formerr(pkt));
        };
        let Some(idx) = self.idx.read().ok().and_then(|g| g.clone()) else {
            self.ctr.not_ready.fetch_add(1, Relaxed);
            return Err(Some(dns::servfail(pkt, &q)));
        };
        if let Some(t) = &self.cfg.test_domain {
            if q.qname.eq_ignore_ascii_case(t.as_bytes()) {
                return Err(Some(dns::null_answer(pkt, &q)));
            }
        }
        let (verdict, pos) = if self.paused.load(Relaxed) { (Verdict::Unlisted, None) } else { idx.lookup(&q.qname) };
        if verdict == Verdict::Block {
            self.ctr.blocked.fetch_add(1, Relaxed);
            // only the query log shows it: no read in the counters mode
            let list = if self.cfg.stats.as_deref() == Some("log") { idx.list_name(idx.list_of(pos)) } else { None };
            self.rec(&q, Res::Blocked, t0, list);
            return Err(Some(dns::nxdomain(pkt, &q)));
        }
        if let Some(r) = self.cache_get(&q, pkt, tcp) {
            self.ctr.cached.fetch_add(1, Relaxed);
            self.rec(&q, Res::Cached, t0, None);
            return Err(Some(r));
        }
        let uq = dns::upstream_query(pkt, &q);
        Ok((q, uq))
    }

    /// The answer for the client from an upstream answer (or SERVFAIL when there is none).
    fn finish(&self, pkt: &[u8], q: &Query, resp: Option<Vec<u8>>, tcp: bool) -> Vec<u8> {
        match resp {
            Some(mut r) => {
                self.ctr.forwarded.fetch_add(1, Relaxed);
                self.rec(q, Res::Forwarded, Instant::now(), None);
                if !tcp {
                    self.cache_put(q, &r);
                }
                r[..2].copy_from_slice(&pkt[..2]);
                r[12..q.qend].copy_from_slice(&pkt[12..q.qend]);
                if !tcp && r.len() > client_limit(q) {
                    return dns::truncated(&r, q.qend);
                }
                r
            }
            None => {
                self.ctr.failed.fetch_add(1, Relaxed);
                dns::servfail(pkt, q)
            }
        }
    }

    /// Synchronous path, used for TCP clients (one thread per connection) and by tests.
    pub fn handle(&self, pkt: &[u8], tcp: bool) -> Option<Vec<u8>> {
        match self.prepare(pkt, tcp) {
            Err(r) => r,
            Ok((q, uq)) => {
                let resp = self.forward_tcp(&uq, &q);
                Some(self.finish(pkt, &q, resp, tcp))
            }
        }
    }

    /// UDP client: answer from the filter or the cache at once, otherwise register the query and return.
    pub fn handle_udp(&self, pkt: &[u8], from: SocketAddr, sock: &Arc<UdpSocket>) {
        match self.prepare(pkt, false) {
            Err(Some(r)) => {
                let _ = sock.send_to(&r, from);
            }
            Err(None) => {}
            Ok((q, mut uq)) => {
                let Ok(mut map) = self.pending.lock() else { return };
                if map.len() >= PENDING_MAX {
                    drop(map);
                    self.ctr.failed.fetch_add(1, Relaxed);
                    let _ = sock.send_to(&dns::servfail(pkt, &q), from);
                    return;
                }
                let mut id;
                loop {
                    id = self.next_id.fetch_add(1, Relaxed);
                    if !map.contains_key(&id) {
                        break;
                    }
                }
                uq[..2].copy_from_slice(&id.to_be_bytes());
                let cur = self.order()[0];
                let now = Instant::now();
                map.insert(id, Pending { client: from, sock: sock.clone(), pkt: pkt[..q.qend].to_vec(), q, uq: uq.clone(), cur, tried: vec![cur], asked_at: vec![now], timed_out: vec![], bad_from: vec![], attempt: 0, waiting: false, sent: now, started: now, last_bad: None });
                drop(map);
                self.act(Step::Send(id, cur, uq));
            }
        }
    }

    /// Decide, under the lock, what happens to `id` after a failed attempt. `attempt`: the attempt the caller saw.
    fn step(&self, map: &mut HashMap<u16, Pending>, id: u16, attempt: Option<u32>, why: Why) -> Step {
        let Some(p) = map.get_mut(&id) else { return Step::Nothing };
        if attempt.map_or(false, |a| a != p.attempt) {
            return Step::Nothing; // the entry moved on since the caller looked
        }
        match why {
            Why::Timeout => {
                if !p.waiting && !p.timed_out.contains(&p.cur) {
                    p.timed_out.push(p.cur);
                }
            }
            Why::Bad(b) => {
                if !p.bad_from.contains(&p.cur) {
                    p.bad_from.push(p.cur);
                }
                p.last_bad = Some(b);
            }
            Why::SendFail => self.note(p.cur, false, 0, &p.q.qname),
        }
        let alive = p.started.elapsed() < Duration::from_millis(TOTAL_MS);
        let cand = if alive && !p.waiting { self.order().into_iter().find(|i| !p.tried.contains(i)) } else { None };
        let all_bad = p.tried.iter().all(|i| p.bad_from.contains(i));
        match cand {
            Some(c) => {
                p.cur = c;
                p.tried.push(c);
                p.asked_at.push(Instant::now());
                p.attempt += 1;
                p.sent = Instant::now();
                Step::Send(id, c, p.uq.clone())
            }
            None if alive && !all_bad => {
                p.waiting = true; // late answers of the upstreams already asked still count
                p.attempt += 1;
                Step::Nothing
            }
            None => Step::Done(map.remove(&id).unwrap()),
        }
    }

    fn act(&self, mut st: Step) {
        loop {
            match st {
                Step::Nothing => return,
                Step::Send(id, c, uq) => {
                    if self.up_sock.send_to(&uq, self.ups[c].addr).is_ok() {
                        return;
                    }
                    let Ok(mut map) = self.pending.lock() else { return };
                    st = self.step(&mut map, id, None, Why::SendFail);
                }
                Step::Done(p) => {
                    // nobody answered in time: no penalty (a slow name, or all are down: SERVFAIL is the answer)
                    let r = self.finish(&p.pkt, &p.q, p.last_bad, false);
                    let _ = p.sock.send_to(&r, p.client);
                    return;
                }
            }
        }
    }

    /// Reader thread: one upstream datagram.
    fn on_upstream(&self, buf: &[u8], from: SocketAddr) {
        if buf.len() < 12 || buf[2] & 0x80 == 0 {
            return;
        }
        let Some(j) = self.ups.iter().position(|u| u.addr == from) else { return };
        let id = u16::from_be_bytes([buf[0], buf[1]]);
        let step_or_done = {
            let Ok(mut map) = self.pending.lock() else { return };
            match map.get(&id) {
                Some(p) if p.tried.contains(&j) && dns::same_question(buf, &p.uq, p.q.qend) => {}
                _ => return, // late, foreign or mismatching
            }
            if Self::bad_rcode(buf) {
                let p = map.get_mut(&id).unwrap();
                if j == p.cur && !p.waiting {
                    let a = p.attempt;
                    Err(self.step(&mut map, id, Some(a), Why::Bad(buf.to_vec())))
                } else {
                    // an upstream that was already waited on answered SERVFAIL: noted, nothing else changes
                    if !p.bad_from.contains(&j) {
                        p.bad_from.push(j);
                    }
                    p.last_bad = Some(buf.to_vec());
                    if p.waiting && p.tried.iter().all(|i| p.bad_from.contains(i)) {
                        Err(Step::Done(map.remove(&id).unwrap()))
                    } else {
                        return;
                    }
                }
            } else {
                Ok(map.remove(&id).unwrap())
            }
        };
        match step_or_done {
            Err(st) => self.act(st),
            Ok(done) => {
                let pos = |i: usize| done.tried.iter().position(|&x| x == i);
                let took = pos(j).map_or(Duration::ZERO, |k| done.asked_at[k].elapsed());
                self.note(j, true, took.as_micros() as u64, &done.q.qname);
                // upstreams that got far more time than the winner needed, and said nothing, are penalised;
                // SERVFAIL givers are penalised because someone else could answer
                let slack = took * 2 + Duration::from_millis(200);
                for &y in &done.timed_out {
                    if y != j && pos(y).map_or(false, |k| done.asked_at[k].elapsed() > slack) {
                        self.note(y, false, 0, &done.q.qname);
                    }
                }
                for &y in done.bad_from.iter().filter(|&&y| y != j) {
                    self.note(y, false, 0, &done.q.qname);
                }
                let r = self.finish(&done.pkt, &done.q, Some(buf.to_vec()), false);
                let _ = done.sock.send_to(&r, done.client);
            }
        }
    }

    /// Timer thread: attempts that got no answer in time move on, the total deadline ends a query.
    fn sweep(&self) {
        let due: Vec<(u16, u32)> = match self.pending.lock() {
            Ok(m) => m
                .iter()
                .filter(|(_, p)| {
                    if p.waiting {
                        p.started.elapsed() > Duration::from_millis(TOTAL_MS)
                    } else {
                        p.sent.elapsed() > Duration::from_millis(attempt_ms(self.ups[p.cur].ewma_us.load(Relaxed)))
                    }
                })
                .map(|(k, p)| (*k, p.attempt))
                .collect(),
            Err(_) => return,
        };
        for (id, a) in due {
            let st = match self.pending.lock() {
                Ok(mut map) => self.step(&mut map, id, Some(a), Why::Timeout),
                Err(_) => return,
            };
            self.act(st);
        }
    }

    /// A penalised upstream is asked a harmless question now and then; an answer clears the penalty.
    fn probe(&self) {
        for i in 0..self.ups.len() {
            if self.ups[i].ewma_us.load(Relaxed) <= 200_000 {
                continue;
            }
            let Ok(s) = UdpSocket::bind("127.0.0.1:0") else { continue };
            let _ = s.set_read_timeout(Some(Duration::from_millis(800)));
            let q = [0xab, 0xcd, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 1]; // . NS IN
            let t = Instant::now();
            let mut b = [0u8; 2048];
            if s.send_to(&q, self.ups[i].addr).is_ok() {
                if let Ok((n, from)) = s.recv_from(&mut b) {
                    if from == self.ups[i].addr && n >= 12 && b[..2] == q[..2] && b[2] & 0x80 != 0 && !Self::bad_rcode(&b[..n]) {
                        self.ups[i].ewma_us.store((t.elapsed().as_micros() as u64).max(1000), Relaxed);
                    }
                }
            }
        }
    }
}

fn mtime(p: &str) -> Option<(SystemTime, u64)> {
    let m = std::fs::metadata(p).ok()?;
    Some((m.modified().ok()?, m.len()))
}

/// Loads the index file now and swaps it in; a file that does not verify leaves the running index alone.
/// Returns (checksum, keys).
fn reload_index(st: &State) -> Result<(u64, usize), String> {
    let _g = st.reload_lock.lock().unwrap();
    let m = &st.cfg.marker;
    LOADING.store(true, Relaxed);
    if !m.is_empty() {
        let _ = std::fs::write(m, format!("opening {}", sig(&st.cfg.index)));
    }
    let seen = mtime(&st.cfg.index);
    let r = load_index(&st.cfg.index);
    if !m.is_empty() {
        let _ = std::fs::remove_file(m);
    }
    LOADING.store(false, Relaxed);
    match r {
        Ok(i) => {
            eprintln!("abl-engine serve: index reloaded, {} keys", i.keys.len());
            let out = (i.sum, i.keys.len());
            *st.idx.write().unwrap() = Some(Arc::new(i));
            *st.index_note.lock().unwrap() = "current";
            *st.seen.lock().unwrap() = seen;
            st.paused.store(!st.cfg.pause_file.is_empty() && std::path::Path::new(&st.cfg.pause_file).exists(), Relaxed);
            Ok(out)
        }
        Err(e) => {
            eprintln!("abl-engine serve: new index rejected ({}), keeping the old one", e);
            Err(e)
        }
    }
}

pub fn run(cfg: Config) -> Result<(), String> {
    install_term_handler(); // before an index is opened: a SIGTERM then waits until the open is over
    let listen = cfg.listen.clone();
    let workers = cfg.workers.max(1);
    let st = State::new(cfg)?;
    let usock = UdpSocket::bind(&listen).map_err(|e| format!("udp bind {}: {}", listen, e))?;
    let tsock = TcpListener::bind(&listen).map_err(|e| format!("tcp bind {}: {}", listen, e))?;
    eprintln!("abl-engine serve: listening on {} with {} index keys", listen, st.idx.read().unwrap().as_ref().map_or(0, |i| i.keys.len()));

    // index hot reload: a new valid file replaces the old one, a broken one is ignored
    {
        let st = st.clone();
        std::thread::spawn(move || {
            let mut last = *st.seen.lock().unwrap();
            loop {
                std::thread::sleep(Duration::from_secs(2));
                let now = mtime(&st.cfg.index);
                // a `reload` through the control socket may have loaded this very file already
                let loaded = *st.seen.lock().unwrap();
                if now.is_some() && now != last && now != loaded {
                    let _ = reload_index(&st); // a broken file is reported and the old index stays
                }
                last = now; // once per file version
            }
        });
    }
    {
        let st = st.clone();
        std::thread::spawn(move || {
            for c in tsock.incoming().flatten() {
                if st.tcp_conns.load(Relaxed) >= 64 {
                    continue;
                }
                st.tcp_conns.fetch_add(1, Relaxed);
                let st = st.clone();
                let st2 = st.clone();
                if std::thread::Builder::new().stack_size(256 * 1024).spawn(move || {
                    let _ = tcp_conn(&st2, c);
                    st2.tcp_conns.fetch_sub(1, Relaxed);
                }).is_err() {
                    st.tcp_conns.fetch_sub(1, Relaxed);
                }
            }
        });
    }
    let usock = Arc::new(usock);
    start_upstream_threads(&st)?;
    start_control(&st)?;
    start_term_watch(&st)?;
    let mut hs = Vec::new();
    for _ in 0..workers {
        let st = st.clone();
        let us = usock.clone();
        hs.push(std::thread::Builder::new().stack_size(256 * 1024).spawn(move || {
            let mut buf = [0u8; 4096];
            loop {
                let Ok((n, from)) = us.recv_from(&mut buf) else { continue };
                st.handle_udp(&buf[..n], from, &us);
            }
        }).map_err(|e| e.to_string())?);
    }
    for h in hs {
        let _ = h.join();
    }
    Ok(())
}

fn start_upstream_threads(st: &Arc<State>) -> Result<(), String> {
    {
        let st = st.clone();
        std::thread::Builder::new().stack_size(256 * 1024).spawn(move || {
            let mut buf = vec![0u8; 8192];
            loop {
                if let Ok((n, from)) = st.up_sock.recv_from(&mut buf) {
                    if n < buf.len() {
                        st.on_upstream(&buf[..n], from); // a datagram that fills the buffer may be cut: dropped
                    }
                }
            }
        }).map_err(|e| e.to_string())?;
    }
    {
        let st = st.clone();
        std::thread::Builder::new().stack_size(256 * 1024).spawn(move || loop {
            std::thread::sleep(Duration::from_millis(50));
            st.sweep();
        }).map_err(|e| e.to_string())?;
    }
    {
        let st = st.clone();
        std::thread::Builder::new().stack_size(256 * 1024).spawn(move || {
            for tick in 0u64.. {
                std::thread::sleep(Duration::from_secs(5));
                st.probe();
                if tick % 12 == 0 && st.stats.is_some() {
                    device_names(&st);
                }
            }
        }).map_err(|e| e.to_string())?;
    }
    Ok(())
}


fn device_names(st: &State) -> HashMap<String, String> {
    let mut seen = st.seen_names.lock().unwrap_or_else(|e| e.into_inner());
    crate::names::current(&st.cfg.leases, &mut seen)
}

/// one line in, the text of `abl-stats.sh summary|page` out
fn control_reply(st: &State, line: &str) -> String {
    let w0: Vec<&str> = line.split_whitespace().collect();
    let sha = |st: &State| st.idx.read().ok().and_then(|g| g.as_ref().map(|i| i.sum)).unwrap_or(0);
    match w0.as_slice() {
        // synchronous: the answer says which index is in use now (the update checks it against the file it installed)
        ["reload"] | ["reload", _] => {
            return match reload_index(st) {
                Ok((sum, keys)) => match w0.get(1) {
                    Some(want) if *want != format!("{:016x}", sum) => format!("ERROR: loaded {:016x}, expected {}\n", sum, want),
                    _ => format!("ok {:016x} {}\n", sum, keys),
                },
                Err(e) => format!("ERROR: {}\n", e),
            }
        }
        ["pause"] => { st.paused.store(true, Relaxed); return "ok paused\n".into(); }
        ["resume"] => { st.paused.store(false, Relaxed); return "ok\n".into(); }
        ["status"] if st.stats.is_none() => {
            let keys = st.idx.read().ok().and_then(|g| g.as_ref().map(|i| i.keys.len())).unwrap_or(0);
            // the keys the LuCI backend reads, with no statistics kept
            return format!("mode=off\nloaded=0\nstopped=\nswitching=0\ndata_kb=0\nlog_kb=0\nlost=0\nsegs=0\nsince=\nindex={}\nkeys={}\nsha={:016x}\npath={}\npaused={}\n", *st.index_note.lock().unwrap(), keys, sha(st), st.cfg.index, st.paused.load(Relaxed) as u8);
        }
        _ => {}
    }
    let Some(stats) = &st.stats else { return "ERROR: statistics are off\n".into() };
    // asked for names only: reading them starts `ip`
    let hosts = if matches!(w0.first(), Some(&"summary") | Some(&"page")) { device_names(st) } else { HashMap::new() };
    let host = |a: &str| hosts.get(a).cloned();
    let w: Vec<&str> = line.split_whitespace().collect();
    match w.as_slice() {
        ["summary"] => stats.summary(now_secs(), &host),
        // page <filter> <n> [since=<epoch>] [search] (a search has no '=')
        ["page", f, n, rest @ ..] if rest.len() <= 2 => {
            let mut since = 0u64;
            let mut search = "";
            for x in rest {
                match x.strip_prefix("since=") {
                    Some(v) => match v.parse() {
                        Ok(v) => since = v,
                        Err(_) => return "ERROR: since: a number\n".into(),
                    },
                    None => search = x,
                }
            }
            match n.parse::<usize>() {
                Ok(n) => stats.page_since(f, n, search, since, &host).unwrap_or_else(|e| format!("ERROR: {}\n", e)),
                Err(_) => "ERROR: page: a number\n".into(),
            }
        }
        ["status"] => {
            let (bytes, since, _) = stats.usage();
            let keys = st.idx.read().ok().and_then(|g| g.as_ref().map(|i| i.keys.len())).unwrap_or(0);
            format!(
                "mode={}\nloaded=1\nstopped=\nswitching=0\ndata_kb={}\nlog_kb={}\nlost=0\nsegs=0\nsince={}\nindex={}\nkeys={}\ntotal={}\nblocked={}\ncached={}\nforwarded={}\nfailed={}\nsha={:016x}\npath={}\npaused={}\n",
                st.cfg.stats.as_deref().unwrap_or("off"),
                bytes / 1024,
                bytes / 1024,
                since,
                *st.index_note.lock().unwrap(),
                keys,
                st.ctr.total.load(Relaxed),
                st.ctr.blocked.load(Relaxed),
                st.ctr.cached.load(Relaxed),
                st.ctr.forwarded.load(Relaxed),
                st.ctr.failed.load(Relaxed),
                sha(st),
                st.cfg.index,
                st.paused.load(Relaxed) as u8
            )
        }
        _ => "ERROR: summary | page all|blocked|allowed <n> [search] | status | reload [sha] | pause | resume\n".into(),
    }
}

fn start_control(st: &Arc<State>) -> Result<(), String> {
    use std::os::unix::net::UnixListener;
    let Some(path) = st.cfg.control.clone() else { return Ok(()) };
    let _ = std::fs::remove_file(&path);
    let l = UnixListener::bind(&path).map_err(|e| format!("control socket {}: {}", path, e))?;
    // the directory is 0750; the socket itself is for the owner and the group only
    { use std::os::unix::fs::PermissionsExt; let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o660)); }
    let st = st.clone();
    std::thread::Builder::new().stack_size(256 * 1024).spawn(move || {
        for c in l.incoming().flatten() {
            let _ = c.set_read_timeout(Some(Duration::from_secs(2)));
            let _ = c.set_write_timeout(Some(Duration::from_secs(5)));
            let mut line = String::new();
            let _ = std::io::BufRead::read_line(&mut std::io::BufReader::new(&c).take(256), &mut line);
            let _ = (&c).write_all(control_reply(&st, line.trim()).as_bytes());
        }
    }).map_err(|e| e.to_string())?;
    Ok(())
}

static LOADING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static TERM: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
extern "C" {
    fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
}
extern "C" fn on_term(_: i32) {
    TERM.store(true, Relaxed);
}

/// SIGTERM / SIGINT: write the hourly counters to the state file and exit
fn install_term_handler() {
    unsafe {
        signal(15, on_term);
        signal(2, on_term);
    }
}

fn start_term_watch(st: &Arc<State>) -> Result<(), String> {
    let st = st.clone();
    std::thread::Builder::new().stack_size(256 * 1024).spawn(move || loop {
        std::thread::sleep(Duration::from_millis(200));
        if TERM.load(Relaxed) {
            // an index being opened is finished first (and its marker removed): SIGTERM is not a crash
            // (the lock is kept until exit: no new load can start in between)
            let _g = st.reload_lock.lock();
            if let (Some(s), false) = (&st.stats, st.cfg.state.is_empty()) {
                let tmp = format!("{}.tmp", st.cfg.state);
                if std::fs::write(&tmp, s.dump_state(now_secs())).is_ok() {
                    let _ = std::fs::rename(&tmp, &st.cfg.state);
                }
            }
            std::process::exit(0);
        }
    }).map_err(|e| e.to_string())?;
    Ok(())
}

/// `abl-engine stats <socket> <command...>`: asks a running serve and prints the answer
pub fn stats_client(sock: &str, cmd: &str) -> Result<String, String> {
    use std::os::unix::net::UnixStream;
    let mut c = UnixStream::connect(sock).map_err(|e| format!("{}: {}", sock, e))?;
    c.set_read_timeout(Some(Duration::from_secs(5))).map_err(|e| e.to_string())?;
    c.write_all(format!("{}\n", cmd).as_bytes()).map_err(|e| e.to_string())?;
    let mut out = String::new();
    c.read_to_string(&mut out).map_err(|e| e.to_string())?;
    Ok(out)
}

/// read exactly buf.len() bytes, but never later than `deadline` (a trickle of single bytes does not extend it)
fn read_by(c: &mut TcpStream, buf: &mut [u8], deadline: Instant) -> std::io::Result<()> {
    let mut got = 0;
    while got < buf.len() {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(std::io::ErrorKind::TimedOut.into());
        }
        c.set_read_timeout(Some(left.min(Duration::from_secs(10))))?;
        match c.read(&mut buf[got..]) {
            Ok(0) => return Err(std::io::ErrorKind::UnexpectedEof.into()),
            Ok(n) => got += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

fn tcp_conn(st: &State, mut c: TcpStream) -> std::io::Result<()> {
    // a connection lives at most 30 s in total (slow-loris), counted over every read
    c.set_write_timeout(Some(Duration::from_secs(5)))?;
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let mut l = [0u8; 2];
        if read_by(&mut c, &mut l, deadline).is_err() {
            return Ok(());
        }
        let n = u16::from_be_bytes(l) as usize;
        let mut b = vec![0u8; n];
        read_by(&mut c, &mut b, deadline)?;
        if let Some(r) = st.handle(&b, true) {
            let mut m = (r.len() as u16).to_be_bytes().to_vec();
            m.extend_from_slice(&r);
            c.write_all(&m)?;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn idx(names: &[(&str, bool)], flags: u32) -> Idx {
        let mut k: Vec<u64> = names.iter().map(|(n, allow)| index::key(n.as_bytes()) | (*allow as u64)).collect();
        k.sort();
        Idx { flags, keys: k, sum: 0, src: None }
    }
    #[test]
    fn longest_suffix_wins() {
        let i = idx(&[("bad.example", false), ("ok.bad.example", true), ("deep.ok.bad.example", false)], 0);
        assert_eq!(i.verdict(b"bad.example"), Verdict::Block);
        assert_eq!(i.verdict(b"www.bad.example"), Verdict::Block);
        assert_eq!(i.verdict(b"ok.bad.example"), Verdict::Allow);
        assert_eq!(i.verdict(b"x.ok.bad.example"), Verdict::Allow);
        assert_eq!(i.verdict(b"deep.ok.bad.example"), Verdict::Block);
        assert_eq!(i.verdict(b"example"), Verdict::Unlisted);
        assert_eq!(i.verdict(b"good.example"), Verdict::Unlisted);
    }
    #[test]
    fn the_list_of_a_block_comes_from_the_companion_file() {
        let dir = format!("{}/abl-src-test-{}", std::env::temp_dir().display(), std::process::id());
        let _ = std::fs::create_dir_all(&dir);
        let ip = format!("{}/i", dir);
        let mut ks = vec![index::key(b"ads.example"), index::key(b"track.example"), index::key(b"ok.example") | 1];
        ks.sort();
        index::write(&ip, 0, &ks).unwrap();
        let sum = index::sum(&ip).unwrap();
        let by = |k: u64| if k == index::key(b"ads.example") { 1u8 } else if k == index::key(b"track.example") { 2 } else { 0 };
        let bytes: Vec<u8> = ks.iter().map(|&k| by(k)).collect();
        index::write_src(&format!("{}.src", ip), sum, &["first".to_string(), "second".to_string()], &bytes).unwrap();
        let i = load_index(&ip).unwrap();
        let (v, pos) = i.lookup(b"x.track.example");
        assert_eq!(v, Verdict::Block);
        assert_eq!(i.list_name(i.list_of(pos)).as_deref(), Some("second"));
        let (_, pos) = i.lookup(b"ads.example");
        assert_eq!(i.list_name(i.list_of(pos)).as_deref(), Some("first"));
        let (v, pos) = i.lookup(b"ok.example");
        assert_eq!((v, i.list_of(pos)), (Verdict::Allow, 0));
        // a companion of another index is ignored
        index::write(&ip, 0, &[2, 4, 6]).unwrap();
        assert!(load_index(&ip).unwrap().src.is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }
    #[test]
    fn the_log_keeps_the_list_name_of_the_index_that_blocked() {
        let dir = format!("{}/abl-src-log-{}", std::env::temp_dir().display(), std::process::id());
        let _ = std::fs::create_dir_all(&dir);
        let ip = format!("{}/i", dir);
        let put = |names: &[&str]| {
            let k = vec![index::key(b"ads.example")];
            index::write(&ip, 0, &k).unwrap();
            let sum = index::sum(&ip).unwrap();
            let n: Vec<String> = names.iter().map(|s| s.to_string()).collect();
            index::write_src(&format!("{}.src", ip), sum, &n, &[n.len() as u8]).unwrap();
        };
        put(&["first"]);
        let st = State::new(Config { index: ip.clone(), upstreams: vec!["127.0.0.1:9".parse().unwrap()], stats: Some("log".into()), workers: 1, ..Default::default() }).unwrap();
        assert_eq!(st.handle(&query("ads.example", false), false).unwrap()[3] & 0xf, 3);
        // the next index numbers its lists otherwise (a list failed to download): the old row keeps its own name
        put(&["other", "second"]);
        assert!(control_reply(&st, "reload").starts_with("ok "));
        assert_eq!(st.handle(&query("ads.example", false), false).unwrap()[3] & 0xf, 3);
        let p = control_reply(&st, "page blocked 0");
        let l: Vec<&str> = p.lines().collect();
        assert!(l[0].ends_with("\tads.example\tsecond") && l[1].ends_with("\tads.example\tfirst"), "{}", p);
        let _ = std::fs::remove_dir_all(&dir);
    }
    #[test]
    fn whitelist_default_deny() {
        let i = idx(&[("ok.example", true)], index::FLAG_WHITELIST);
        assert_eq!(i.verdict(b"ok.example"), Verdict::Allow);
        assert_eq!(i.verdict(b"other.example"), Verdict::Block);
    }

    fn query(name: &str, edns: bool) -> Vec<u8> {
        let mut p = vec![0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, edns as u8];
        for l in name.split('.') {
            p.push(l.len() as u8);
            p.extend_from_slice(l.as_bytes());
        }
        p.extend_from_slice(&[0, 0, 1, 0, 1]);
        if edns {
            p.extend_from_slice(&[0, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 0]);
        }
        p
    }
    /// response to `q`: NOERROR with `n` A records of TTL `ttl`, or (n == 0) NXDOMAIN with a SOA (ttl, minimum)
    fn response(q: &[u8], qend: usize, n: usize, ttl: u32, soa_min: u32) -> Vec<u8> {
        let mut r = q[..qend].to_vec();
        r[2] = 0x81;
        r[3] = 0x80 | if n == 0 { 3 } else { 0 };
        r[10] = 0;
        r[11] = 0;
        if n > 0 {
            r[7] = n as u8;
            for k in 0..n {
                r.extend_from_slice(&[0xc0, 0x0c, 0, 1, 0, 1]);
                r.extend_from_slice(&ttl.to_be_bytes());
                r.extend_from_slice(&[0, 4, 1, 2, 3, k as u8]);
            }
        } else {
            r[9] = 1;
            r.extend_from_slice(&[0xc0, 0x0c, 0, 6, 0, 1]);
            r.extend_from_slice(&ttl.to_be_bytes());
            let mut rd = vec![0, 0]; // mname ".", rname "."
            rd.extend_from_slice(&[0; 16]);
            rd.extend_from_slice(&soa_min.to_be_bytes());
            r.extend_from_slice(&(rd.len() as u16).to_be_bytes());
            r.extend_from_slice(&rd);
        }
        r
    }
    fn state(index: Option<&[(&str, bool)]>) -> Arc<State> {
        let path = format!("{}/abl-serve-test-{}-{:?}", std::env::temp_dir().display(), std::process::id(), std::thread::current().id());
        let _ = std::fs::remove_file(&path);
        let _ = std::fs::remove_file(format!("{}.prev", path));
        if let Some(names) = index {
            let mut k: Vec<u64> = names.iter().map(|(n, a)| index::key(n.as_bytes()) | (*a as u64)).collect();
            k.sort();
            index::write(&path, 0, &k).unwrap();
        }
        State::new(Config { listen: String::new(), index: path, upstreams: vec!["127.0.0.1:9".parse().unwrap()], cache_size: 16, test_domain: None, workers: 1, ..Default::default() }).unwrap()
    }
    #[test]
    fn cache_returns_the_clients_question_case() {
        let st = state(Some(&[]));
        let q1 = query("Mixed.Example.ORG", false);
        let p1 = dns::parse_query(&q1).unwrap();
        st.cache_put(&p1, &response(&q1, p1.qend, 1, 60, 0));
        let mut q2 = query("mIXED.eXAMPLE.org", false);
        q2[0] = 0xab;
        let p2 = dns::parse_query(&q2).unwrap();
        let r = st.cache_get(&p2, &q2, false).expect("hit");
        assert_eq!(&r[12..p2.qend], &q2[12..p2.qend]);
        assert_eq!(&r[..2], &[0xab, 0x34]);
    }
    #[test]
    fn cache_key_separates_edns_and_truncates_big_answers() {
        let st = state(Some(&[]));
        let q = query("big.example.org", true);
        let p = dns::parse_query(&q).unwrap();
        st.cache_put(&p, &response(&q, p.qend, 40, 60, 0)); // ~ 700 bytes
        let plain = query("big.example.org", false);
        let pp = dns::parse_query(&plain).unwrap();
        assert!(st.cache_get(&pp, &plain, false).is_none(), "EDNS and plain clients must not share entries");
        let hit = st.cache_get(&p, &q, false).unwrap();
        assert!(hit.len() > 512 && hit[2] & 2 == 0); // client advertised 4096
        // the same entry for a client that advertises 512 only: truncated
        let mut small = q.clone();
        let l = small.len();
        small[l - 8] = 0x02; // OPT class field = udp size 512
        small[l - 7] = 0x00;
        let ps = dns::parse_query(&small).unwrap();
        let t = st.cache_get(&ps, &small, false).unwrap();
        assert_eq!(t.len(), ps.qend);
        assert!(t[2] & 2 != 0);
        let over_tcp = st.cache_get(&ps, &small, true).unwrap();
        assert!(over_tcp.len() > 512);
    }
    #[test]
    fn negative_ttl_is_min_of_soa_ttl_and_minimum() {
        let st = state(Some(&[]));
        let q = query("nx.example.org", false);
        let p = dns::parse_query(&q).unwrap();
        st.cache_put(&p, &response(&q, p.qend, 0, 300, 5));
        let c = st.cache.lock().unwrap();
        assert_eq!(c.map.values().next().unwrap().ttl, 5);
    }
    #[test]
    fn not_ready_answers_servfail_then_blocks_after_index() {
        let st = state(None);
        assert!(st.idx.read().unwrap().as_ref().unwrap().keys.is_empty(), "no index at all: an empty one, nothing blocked");
        let st = state(Some(&[("blocked.example", false)]));
        let r = st.handle(&query("www.blocked.example", false), false).unwrap();
        assert_eq!(r[3] & 0xf, 3);
    }
    #[test]
    fn prev_index_is_used_when_the_current_one_is_broken() {
        let st = state(Some(&[("old.example", false)]));
        let path = st.cfg.index.clone();
        std::fs::rename(&path, format!("{}.prev", path)).unwrap();
        std::fs::write(&path, b"garbage").unwrap();
        let st2 = State::new(Config { listen: String::new(), index: path, upstreams: vec!["127.0.0.1:9".parse().unwrap()], cache_size: 0, test_domain: None, workers: 1, ..Default::default() }).unwrap();
        let r = st2.handle(&query("x.old.example", false), false).unwrap();
        assert_eq!(r[3] & 0xf, 3);
    }

    /// fake upstream: `silent` never answers, otherwise answers every A query with 1.2.3.4
    fn fake_upstream(silent: bool) -> SocketAddr {
        let s = UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = s.local_addr().unwrap();
        std::thread::spawn(move || {
            let mut b = [0u8; 2048];
            while let Ok((n, from)) = s.recv_from(&mut b) {
                if silent {
                    continue;
                }
                let q = &b[..n];
                if let Some(p) = dns::parse_query(q) {
                    let _ = s.send_to(&response(q, p.qend, 1, 60, 0), from);
                }
            }
        });
        addr
    }
    fn client() -> (Arc<UdpSocket>, SocketAddr) {
        let c = UdpSocket::bind("127.0.0.1:0").unwrap();
        c.set_read_timeout(Some(Duration::from_millis(8000))).unwrap();
        let a = c.local_addr().unwrap();
        (Arc::new(c), a)
    }
    fn state_with(ups: Vec<SocketAddr>, blocked: &[&str]) -> Arc<State> {
        let path = format!("{}/abl-serve-async-{}-{:?}", std::env::temp_dir().display(), std::process::id(), std::thread::current().id());
        let mut k: Vec<u64> = blocked.iter().map(|n| index::key(n.as_bytes())).collect();
        k.sort();
        index::write(&path, 0, &k).unwrap();
        let st = State::new(Config { listen: String::new(), index: path, upstreams: ups, cache_size: 0, test_domain: None, workers: 1, ..Default::default() }).unwrap();
        start_upstream_threads(&st).unwrap();
        st
    }
    #[test]
    fn silent_upstream_does_not_block_other_queries() {
        let st = state_with(vec![fake_upstream(true)], &["blocked.example"]);
        let (srv, _) = client();
        let (c, _) = client();
        let caddr = c.local_addr().unwrap();
        for i in 0..100 {
            st.handle_udp(&query(&format!("silent{}.example.org", i), false), caddr, &srv);
        }
        let t = Instant::now();
        st.handle_udp(&query("www.blocked.example", false), caddr, &srv);
        let mut b = [0u8; 512];
        let (n, _) = c.recv_from(&mut b).unwrap();
        assert_eq!(b[3] & 0xf, 3, "NXDOMAIN");
        assert!(t.elapsed() < Duration::from_millis(200) && n > 12);
    }
    #[test]
    fn dead_upstream_fails_over_to_the_next_one() {
        let dead = fake_upstream(true);
        let live = fake_upstream(false);
        let st = state_with(vec![dead, live], &[]);
        st.ups[1].ewma_us.store(50_000, Relaxed); // the dead one is tried first
        let (srv, _) = client();
        let (c, _) = client();
        st.handle_udp(&query("a.example.org", false), c.local_addr().unwrap(), &srv);
        let mut b = [0u8; 512];
        let (n, _) = c.recv_from(&mut b).unwrap();
        assert!(n > 12 && b[3] & 0xf == 0 && b[7] == 1, "answer from the live upstream");
        assert_eq!(&b[..2], &[0x12, 0x34], "client id restored");
        // the dead one is now penalised: the next query goes straight to the live one
        let t = Instant::now();
        st.handle_udp(&query("b.example.org", false), c.local_addr().unwrap(), &srv);
        c.recv_from(&mut b).unwrap();
        assert!(t.elapsed() < Duration::from_millis(300));
    }
    #[test]
    fn all_upstreams_silent_gives_servfail() {
        let st = state_with(vec![fake_upstream(true), fake_upstream(true), fake_upstream(true)], &[]);
        let (srv, _) = client();
        let (c, _) = client();
        st.handle_udp(&query("z.example.org", false), c.local_addr().unwrap(), &srv);
        let mut b = [0u8; 512];
        c.recv_from(&mut b).unwrap();
        assert_eq!(b[3] & 0xf, 2);
    }

    #[test]
    fn stats_are_recorded_and_served_over_the_control_text() {
        let path = format!("{}/abl-serve-stats-{}", std::env::temp_dir().display(), std::process::id());
        let mut k = vec![index::key(b"blocked.example")];
        k.sort();
        index::write(&path, 0, &k).unwrap();
        let leases = format!("{}.leases", path);
        std::fs::write(&leases, "1796400000 aa:bb:cc:dd:ee:01 10.0.0.5 laptop *\n").unwrap();
        let st = State::new(Config { index: path, upstreams: vec!["127.0.0.1:9".parse().unwrap()], stats: Some("log".into()), leases, workers: 1, ..Default::default() }).unwrap();
        let mut q = query("www.blocked.example", true);
        let l = q.len();
        q.truncate(l - 2);
        let opt = [0u8, 8, 0, 8, 0, 1, 32, 0, 10, 0, 0, 5];
        q.extend_from_slice(&(opt.len() as u16).to_be_bytes());
        q.extend_from_slice(&opt);
        assert_eq!(st.handle(&q, false).unwrap()[3] & 0xf, 3);
        let s = control_reply(&st, "summary");
        assert!(s.contains(" 1 1 0 0\n") && s.contains("top_blocked 1 www.blocked.example") && s.contains("top_client 1 10.0.0.5 laptop"), "{}", s);
        let p = control_reply(&st, "page blocked 0");
        assert!(p.contains("\t10.0.0.5\tlaptop\tA\tb\twww.blocked.example\t-\n") && p.ends_with("more 0\n"), "{}", p);
        assert!(control_reply(&st, "page all x").starts_with("ERROR"));
        // a time window: since= in any place after the page number, a search beside it
        assert!(control_reply(&st, "page blocked 0 since=1 blocked").contains("www.blocked.example"));
        assert!(control_reply(&st, "page blocked 0 blocked since=1").contains("www.blocked.example"));
        assert!(!control_reply(&st, "page blocked 0 since=99999999999").contains("www.blocked.example"));
        assert!(control_reply(&st, "page all 0 since=x").starts_with("ERROR"));
        assert!(control_reply(&st, "status").contains("blocked=1"));
    }

    fn slow_upstream(delay_ms: u64) -> SocketAddr {
        let s = Arc::new(UdpSocket::bind("127.0.0.1:0").unwrap());
        let addr = s.local_addr().unwrap();
        std::thread::spawn(move || {
            let mut b = [0u8; 2048];
            while let Ok((n, from)) = s.recv_from(&mut b) {
                let q = b[..n].to_vec();
                let s2 = s.clone();
                std::thread::spawn(move || {
                    std::thread::sleep(Duration::from_millis(delay_ms));
                    if let Some(p) = dns::parse_query(&q) {
                        let _ = s2.send_to(&response(&q, p.qend, 1, 60, 0), from);
                    }
                });
            }
        });
        addr
    }
    #[test]
    fn a_slow_name_is_answered_not_servfailed_and_nobody_is_penalised() {
        let st = state_with(vec![slow_upstream(1200)], &[]);
        let (srv, _) = client();
        let (c, _) = client();
        let t = Instant::now();
        st.handle_udp(&query("slow.example.org", false), c.local_addr().unwrap(), &srv);
        let mut b = [0u8; 512];
        c.recv_from(&mut b).unwrap();
        assert_eq!(b[3] & 0xf, 0, "answer, not SERVFAIL");
        assert!(t.elapsed() > Duration::from_millis(1000));
        assert!(st.ups[0].ewma_us.load(Relaxed) < 500_000, "only the measured slowness, no penalty");
    }
    /// answers SERVFAIL at once
    fn servfail_upstream() -> SocketAddr {
        let s = UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = s.local_addr().unwrap();
        std::thread::spawn(move || {
            let mut b = [0u8; 2048];
            while let Ok((n, from)) = s.recv_from(&mut b) {
                if let Some(p) = dns::parse_query(&b[..n]) {
                    let mut r = b[..p.qend].to_vec();
                    r[2] = 0x81;
                    r[3] = 0x82;
                    r[6..12].fill(0);
                    let _ = s.send_to(&r, from);
                }
            }
        });
        addr
    }
    fn ask_one(st: &Arc<State>, name: &str) -> (u8, Duration) {
        let (srv, _) = client();
        let (c, _) = client();
        let t = Instant::now();
        st.handle_udp(&query(name, false), c.local_addr().unwrap(), &srv);
        let mut b = [0u8; 512];
        c.recv_from(&mut b).unwrap();
        (b[3] & 0xf, t.elapsed())
    }
    #[test]
    fn a_late_winner_does_not_punish_upstreams_that_had_less_time_than_it_took() {
        let st = state_with(vec![slow_upstream(2500), fake_upstream(true), fake_upstream(true)], &[]);
        st.ups[0].ewma_us.store(1_000, Relaxed);
        st.ups[1].ewma_us.store(2_000, Relaxed);
        st.ups[2].ewma_us.store(3_000, Relaxed);
        let (rc, _) = ask_one(&st, "late.example.org");
        assert_eq!(rc, 0);
        assert!(st.ups[1].ewma_us.load(Relaxed) < 100_000 && st.ups[2].ewma_us.load(Relaxed) < 100_000, "they waited less than the winner needed");
    }
    #[test]
    fn a_silent_upstream_is_punished_when_another_answers_at_once() {
        let st = state_with(vec![fake_upstream(true), fake_upstream(false)], &[]);
        st.ups[0].ewma_us.store(1_000, Relaxed);
        st.ups[1].ewma_us.store(2_000, Relaxed);
        let (rc, el) = ask_one(&st, "a.example.org");
        assert_eq!(rc, 0);
        assert!(el > Duration::from_millis(700) && el < Duration::from_millis(1500));
        assert!(st.ups[0].ewma_us.load(Relaxed) > 1_000_000, "silent for 800 ms while the other answered in no time");
        assert!(st.ups[1].ewma_us.load(Relaxed) < 100_000);
    }
    #[test]
    fn servfail_from_everyone_is_returned_at_once_and_punishes_nobody() {
        let st = state_with(vec![servfail_upstream(), servfail_upstream(), servfail_upstream()], &[]);
        let (rc, el) = ask_one(&st, "broken.example.org");
        assert_eq!(rc, 2);
        assert!(el < Duration::from_millis(500), "{:?}", el);
        for u in &st.ups {
            assert!(u.ewma_us.load(Relaxed) < 100_000, "a broken name is nobody's fault");
        }
    }
    #[test]
    fn servfail_then_a_good_answer_punishes_the_servfail_giver() {
        let st = state_with(vec![servfail_upstream(), fake_upstream(false)], &[]);
        st.ups[0].ewma_us.store(1_000, Relaxed);
        st.ups[1].ewma_us.store(2_000, Relaxed);
        let (rc, el) = ask_one(&st, "x.example.org");
        assert_eq!(rc, 0);
        assert!(el < Duration::from_millis(500));
        assert!(st.ups[0].ewma_us.load(Relaxed) > 1_000_000);
    }
    #[test]
    fn a_label_with_a_dot_is_refused_with_formerr() {
        let mut p = vec![0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0];
        p.push(15);
        p.extend_from_slice(b"www.example.org");
        p.extend_from_slice(&[0, 0, 1, 0, 1]);
        assert!(dns::parse_query(&p).is_none());
        let st = state(Some(&[]));
        let r = st.handle(&p, false).unwrap();
        assert_eq!((r[3] & 0xf, r[2] & 0x80), (1, 0x80));
    }
    #[test]
    fn tcp_deadline_is_total_not_per_read() {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let h = std::thread::spawn(move || {
            let (mut c, _) = l.accept().unwrap();
            let t = Instant::now();
            let mut b = [0u8; 100];
            let r = read_by(&mut c, &mut b, Instant::now() + Duration::from_millis(600));
            (r.is_err(), t.elapsed())
        });
        let mut s = TcpStream::connect(addr).unwrap();
        for _ in 0..10 {
            let _ = s.write_all(&[1]);
            std::thread::sleep(Duration::from_millis(200));
        }
        let (err, el) = h.join().unwrap();
        assert!(err && el < Duration::from_millis(1100), "{:?}", el);
    }
    #[test]
    fn opening_marker_skips_the_suspect_index_and_write_keeps_prev() {
        let dir = format!("{}/abl-marker-{}", std::env::temp_dir().display(), std::process::id());
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let idx = format!("{}/i", dir);
        let mut a = vec![index::key(b"old.example")];
        a.sort();
        index::write(&idx, 0, &a).unwrap();
        let mut b = vec![index::key(b"new.example")];
        b.sort();
        index::write(&idx, 0, &b).unwrap(); // the first one becomes .prev
        let marker = format!("{}/m", dir);
        std::fs::write(&marker, format!("opening {}", sig(&idx))).unwrap();
        let cfg = Config { index: idx.clone(), marker: marker.clone(), ..Default::default() };
        let (i, _, _) = open_index(&cfg);
        assert_eq!(i.verdict(b"old.example"), Verdict::Block, ".prev used after a start that did not get past opening");
        assert_eq!(i.verdict(b"new.example"), Verdict::Unlisted);
        assert!(std::fs::read_to_string(&marker).unwrap().starts_with("skip-current "), "kept until a new index file loads");
        let (i, _, _) = open_index(&cfg);
        assert_eq!(i.verdict(b"old.example"), Verdict::Block, "still skipping the suspect");
        std::fs::write(&marker, format!("opening-prev {}", sig(&idx))).unwrap();
        let (i, _, n) = open_index(&cfg);
        assert!(i.keys.is_empty() && n == "empty", "a start died on .prev as well: empty");
        assert!(std::fs::read_to_string(&marker).unwrap().starts_with("skip-all "));
        std::fs::remove_file(&marker).unwrap();
        let (i, _, _) = open_index(&cfg);
        assert_eq!(i.verdict(b"new.example"), Verdict::Block);
        assert!(!std::path::Path::new(&marker).exists(), "removed after a good open");
        std::fs::write(&idx, b"junk").unwrap();
        std::fs::remove_file(format!("{}.prev", idx)).unwrap();
        let (i, _, _) = open_index(&cfg);
        assert!(i.keys.is_empty(), "no usable index: empty, nothing blocked");
    }

    #[test]
    fn wildcard_blocks_strict_subdomains_only() {
        let mut k = vec![index::key(b"*.wild.test"), index::key(b"tie.test"), index::key(b"tie.test") | 1, index::key(b"sub.blk.test") | 1, index::key(b"blk.test")];
        k.sort();
        let i = Idx { flags: index::FLAG_WILDCARD, keys: k, sum: 0, src: None };
        assert_eq!(i.verdict(b"a.wild.test"), Verdict::Block);
        assert_eq!(i.verdict(b"b.a.wild.test"), Verdict::Block);
        assert_eq!(i.verdict(b"wild.test"), Verdict::Unlisted);
        assert_eq!(i.verdict(b"xwild.test"), Verdict::Unlisted);
        assert_eq!(i.verdict(b"x.tie.test"), Verdict::Block, "a tie is a block");
        assert_eq!(i.verdict(b"sub.blk.test"), Verdict::Allow);
        assert_eq!(i.verdict(b"deep.sub.blk.test"), Verdict::Allow);
        assert_eq!(i.verdict(b"other.blk.test"), Verdict::Block);
        // an exception `*.ok.test` inside a blocked `test`-less zone: strict subdomains only
        let mut k2 = vec![index::key(b"zone.test"), index::key(b"*.ok.zone.test") | 1];
        k2.sort();
        let w = Idx { flags: index::FLAG_WILDCARD, keys: k2, sum: 0, src: None };
        assert_eq!(w.verdict(b"ok.zone.test"), Verdict::Block, "the exception covers strict subdomains only");
        assert_eq!(w.verdict(b"x.ok.zone.test"), Verdict::Allow);
        assert_eq!(w.verdict(b"other.zone.test"), Verdict::Block);
        let mut k3 = vec![index::key(b"*.ok.test") | 1];
        k3.sort();
        let wl = Idx { flags: index::FLAG_WILDCARD | index::FLAG_WHITELIST, keys: k3, sum: 0, src: None };
        assert_eq!(wl.verdict(b"x.ok.test"), Verdict::Allow, "whitelist mode: *.d lets the subdomains through");
        assert_eq!(wl.verdict(b"ok.test"), Verdict::Block);
        // without the flag the literal key is never probed
        let j = Idx { flags: 0, keys: i.keys.clone(), sum: 0, src: None };
        assert_eq!(j.verdict(b"a.wild.test"), Verdict::Unlisted);
    }
    #[test]
    fn marker_about_another_file_is_ignored() {
        let dir = format!("{}/abl-marker2-{}", std::env::temp_dir().display(), std::process::id());
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let idx = format!("{}/i", dir);
        index::write(&idx, 0, &[index::key(b"x.example")]).unwrap();
        let marker = format!("{}/m", dir);
        std::fs::write(&marker, "opening 1-2").unwrap(); // a signature of some other file
        let (i, _, n) = open_index(&Config { index: idx.clone(), marker: marker.clone(), ..Default::default() });
        assert_eq!((i.verdict(b"x.example"), n), (Verdict::Block, "current"), "the new file gets its chance");
    }

    #[test]
    fn reload_is_synchronous_and_checks_the_expected_sum() {
        let path = format!("{}/abl-serve-reload-{}", std::env::temp_dir().display(), std::process::id());
        index::write(&path, 0, &[index::key(b"one.example")]).unwrap();
        let st = State::new(Config { index: path.clone(), upstreams: vec!["127.0.0.1:9".parse().unwrap()], workers: 1, ..Default::default() }).unwrap();
        assert_eq!(st.idx.read().unwrap().as_ref().unwrap().sum, index::sum(&path).unwrap());
        index::write(&path, 0, &[index::key(b"one.example"), index::key(b"two.example")].iter().copied().collect::<std::collections::BTreeSet<_>>().into_iter().collect::<Vec<_>>()).unwrap();
        let want = format!("{:016x}", index::sum(&path).unwrap());
        assert!(control_reply(&st, "reload 0000000000000001").starts_with("ERROR: loaded"));
        let r = control_reply(&st, &format!("reload {}", want));
        assert_eq!(r, format!("ok {} 2\n", want));
        assert!(control_reply(&st, "status").contains(&format!("sha={}", want)), "status works with statistics off");
        std::fs::write(&path, b"garbage").unwrap();
        assert!(control_reply(&st, "reload").starts_with("ERROR"), "a broken file is refused");
        assert!(control_reply(&st, "status").contains("keys=2"), "and the old index stays");
    }

    #[test]
    fn pause_forwards_everything_until_a_reload() {
        let path = format!("{}/abl-serve-pause-{}", std::env::temp_dir().display(), std::process::id());
        index::write(&path, 0, &[index::key(b"blocked.example")]).unwrap();
        let st = State::new(Config { index: path.clone(), upstreams: vec!["127.0.0.1:9".parse().unwrap()], workers: 1, ..Default::default() }).unwrap();
        let q = query("blocked.example", false);
        assert_eq!(st.handle(&q, false).unwrap()[3] & 0xf, 3);
        assert!(control_reply(&st, "pause").starts_with("ok"));
        assert!(control_reply(&st, "status").contains("paused=1"));
        assert!(st.handle(&q, false).is_none() || st.handle(&q, false).map_or(true, |r| r[3] & 0xf != 3), "paused: not blocked");
        assert!(control_reply(&st, "reload").starts_with("ok"));
        assert!(control_reply(&st, "status").contains("paused=0"));
        assert_eq!(st.handle(&q, false).unwrap()[3] & 0xf, 3);
        control_reply(&st, "pause");
        control_reply(&st, "resume");
        assert_eq!(st.handle(&q, false).unwrap()[3] & 0xf, 3);
    }
}
