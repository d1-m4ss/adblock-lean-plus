//! `abl-engine serve`: DNS filter between dnsmasq and the DoH proxies (scheme B1, see native-poc/CONTRACT.md).
//! std only: UDP worker threads + one thread per TCP connection (bounded), a response cache, EWMA upstream choice,
//! index hot reload by file change. The blocklist is checked before the cache, so a new index applies at once.
use crate::dns::{self, Query};
use crate::index;
use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering::Relaxed};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime};

pub struct Config {
    pub listen: String,
    pub index: String,
    pub upstreams: Vec<SocketAddr>,
    pub cache_size: usize,
    pub test_domain: Option<String>,
    pub workers: usize,
}

pub struct Idx {
    pub flags: u32,
    pub keys: Vec<u64>,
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
        let mut start = 0;
        loop {
            let suf = &name[start..];
            let k = index::key(suf);
            if self.keys.binary_search(&k).is_ok() {
                return Verdict::Block;
            }
            if self.keys.binary_search(&(k | 1)).is_ok() {
                return Verdict::Allow;
            }
            match suf.iter().position(|&c| c == b'.') {
                Some(p) => start += p + 1,
                None => break,
            }
        }
        if self.flags & index::FLAG_WHITELIST != 0 {
            Verdict::Block
        } else {
            Verdict::Unlisted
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
}

fn load_index(path: &str) -> Result<Idx, String> {
    let (flags, keys) = index::read(path)?;
    Ok(Idx { flags, keys })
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
        // start from the current index, else from the previous one, else not ready (and keep looking)
        let idx = match load_index(&cfg.index) {
            Ok(i) => Some(Arc::new(i)),
            Err(e) => {
                eprintln!("abl-engine serve: index {}: {}", cfg.index, e);
                match load_index(&format!("{}.prev", cfg.index)) {
                    Ok(i) => {
                        eprintln!("abl-engine serve: using {}.prev", cfg.index);
                        Some(Arc::new(i))
                    }
                    Err(e2) => {
                        eprintln!("abl-engine serve: {}.prev: {}; NOT READY (answering SERVFAIL until an index appears)", cfg.index, e2);
                        None
                    }
                }
            }
        };
        let ups = cfg.upstreams.iter().map(|a| Upstream { addr: *a, ewma_us: AtomicU64::new(1000) }).collect();
        let cap = cfg.cache_size;
        Ok(Arc::new(State {
            cfg,
            idx: RwLock::new(idx),
            ups,
            cache: Mutex::new(Cache { map: HashMap::new(), order: VecDeque::new(), cap, bytes: 0 }),
            ctr: Counters::default(),
            tcp_conns: AtomicUsize::new(0),
        }))
    }

    fn order(&self) -> Vec<usize> {
        let mut v: Vec<usize> = (0..self.ups.len()).collect();
        v.sort_by_key(|&i| self.ups[i].ewma_us.load(Relaxed));
        v
    }

    /// EWMA of the round trip; a timeout or SERVFAIL/REFUSED adds a penalty that decays by itself
    fn note(&self, i: usize, ok: bool, us: u64) {
        let u = &self.ups[i];
        let old = u.ewma_us.load(Relaxed);
        let new = if ok { (old * 7 + us) / 8 } else { (old + 2_000_000).min(10_000_000) };
        u.ewma_us.store(new, Relaxed);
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

    fn forward_udp(&self, uq: &[u8], q: &Query, sock: &UdpSocket) -> Option<Vec<u8>> {
        let mut buf = [0u8; 4096];
        let mut last_bad: Option<Vec<u8>> = None;
        let deadline = Instant::now() + Duration::from_millis(2500);
        for i in self.order() {
            if Instant::now() >= deadline {
                break;
            }
            let t = Instant::now();
            if sock.send_to(uq, self.ups[i].addr).is_err() {
                self.note(i, false, 0);
                continue;
            }
            loop {
                match sock.recv_from(&mut buf) {
                    Ok((n, from)) if from == self.ups[i].addr && n >= 12 && buf[..2] == uq[..2] && dns::same_question(&buf[..n], uq, q.qend) => {
                        if Self::bad_rcode(&buf[..n]) {
                            self.note(i, false, 0);
                            last_bad = Some(buf[..n].to_vec());
                        } else {
                            self.note(i, true, t.elapsed().as_micros() as u64);
                            return Some(buf[..n].to_vec());
                        }
                        break;
                    }
                    Ok(_) => continue, // late, foreign or mismatching packet
                    Err(_) => {
                        self.note(i, false, 0);
                        break;
                    }
                }
            }
        }
        last_bad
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
                        self.note(i, false, 0);
                        last_bad = Some(r);
                    } else {
                        self.note(i, true, t.elapsed().as_micros() as u64);
                        return Some(r);
                    }
                }
                _ => self.note(i, false, 0),
            }
        }
        last_bad
    }

    /// One query -> one response (None: unparsable, no answer is sent). `tcp`: the client came over TCP.
    pub fn handle(&self, pkt: &[u8], tcp: bool, usock: Option<&UdpSocket>) -> Option<Vec<u8>> {
        self.ctr.total.fetch_add(1, Relaxed);
        let Some(q) = dns::parse_query(pkt) else {
            self.ctr.malformed.fetch_add(1, Relaxed);
            return None;
        };
        let Some(idx) = self.idx.read().ok()?.clone() else {
            self.ctr.not_ready.fetch_add(1, Relaxed);
            return Some(dns::servfail(pkt, &q));
        };
        if let Some(t) = &self.cfg.test_domain {
            if q.qname.eq_ignore_ascii_case(t.as_bytes()) {
                return Some(dns::null_answer(pkt, &q));
            }
        }
        if idx.verdict(&q.qname) == Verdict::Block {
            self.ctr.blocked.fetch_add(1, Relaxed);
            return Some(dns::nxdomain(pkt, &q));
        }
        if let Some(r) = self.cache_get(&q, pkt, tcp) {
            self.ctr.cached.fetch_add(1, Relaxed);
            return Some(r);
        }
        let uq = dns::upstream_query(pkt, &q);
        let resp = if tcp { self.forward_tcp(&uq, &q) } else { usock.and_then(|s| self.forward_udp(&uq, &q, s)) };
        match resp {
            Some(mut r) => {
                self.ctr.forwarded.fetch_add(1, Relaxed);
                if !tcp {
                    self.cache_put(&q, &r);
                }
                r[..2].copy_from_slice(&pkt[..2]);
                r[12..q.qend].copy_from_slice(&pkt[12..q.qend]);
                if !tcp && r.len() > client_limit(&q) {
                    return Some(dns::truncated(&r, q.qend));
                }
                Some(r)
            }
            None => {
                self.ctr.failed.fetch_add(1, Relaxed);
                Some(dns::servfail(pkt, &q))
            }
        }
    }
}

fn mtime(p: &str) -> Option<(SystemTime, u64)> {
    let m = std::fs::metadata(p).ok()?;
    Some((m.modified().ok()?, m.len()))
}

pub fn run(cfg: Config) -> Result<(), String> {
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
            let mut last = if st.idx.read().unwrap().is_some() { mtime(&st.cfg.index) } else { None };
            loop {
                std::thread::sleep(Duration::from_secs(2));
                let now = mtime(&st.cfg.index);
                if now.is_some() && now != last {
                    match load_index(&st.cfg.index) {
                        Ok(i) => {
                            eprintln!("abl-engine serve: index reloaded, {} keys", i.keys.len());
                            *st.idx.write().unwrap() = Some(Arc::new(i));
                            last = now;
                        }
                        Err(e) => {
                            eprintln!("abl-engine serve: new index rejected ({}), keeping the old one", e);
                            last = now; // report once per file version
                        }
                    }
                }
                for u in &st.ups {
                    // a penalised upstream drifts back so that it gets retried
                    let v = u.ewma_us.load(Relaxed);
                    if v > 1_000 {
                        u.ewma_us.store(v - v / 8, Relaxed);
                    }
                }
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
    let mut hs = Vec::new();
    for _ in 0..workers {
        let st = st.clone();
        let us = usock.try_clone().map_err(|e| e.to_string())?;
        hs.push(std::thread::Builder::new().stack_size(256 * 1024).spawn(move || {
            let up = UdpSocket::bind("127.0.0.1:0").or_else(|_| UdpSocket::bind("0.0.0.0:0")).expect("upstream socket");
            let _ = up.set_read_timeout(Some(Duration::from_millis(800)));
            let mut buf = [0u8; 4096];
            loop {
                let Ok((n, from)) = us.recv_from(&mut buf) else { continue };
                if let Some(r) = st.handle(&buf[..n], false, Some(&up)) {
                    let _ = us.send_to(&r, from);
                }
            }
        }).map_err(|e| e.to_string())?);
    }
    for h in hs {
        let _ = h.join();
    }
    Ok(())
}

fn tcp_conn(st: &State, mut c: TcpStream) -> std::io::Result<()> {
    // a connection lives at most 30 s in total (slow-loris), and each read waits at most 10 s
    c.set_read_timeout(Some(Duration::from_secs(10)))?;
    c.set_write_timeout(Some(Duration::from_secs(5)))?;
    let born = Instant::now();
    loop {
        if born.elapsed() > Duration::from_secs(30) {
            return Ok(());
        }
        let mut l = [0u8; 2];
        if c.read_exact(&mut l).is_err() {
            return Ok(());
        }
        let n = u16::from_be_bytes(l) as usize;
        let mut b = vec![0u8; n];
        c.read_exact(&mut b)?;
        if let Some(r) = st.handle(&b, true, None) {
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
        Idx { flags, keys: k }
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
        State::new(Config { listen: String::new(), index: path, upstreams: vec!["127.0.0.1:9".parse().unwrap()], cache_size: 16, test_domain: None, workers: 1 }).unwrap()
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
        let q = query("a.example.org", false);
        let r = st.handle(&q, false, None).unwrap();
        assert_eq!(r[3] & 0xf, 2);
        let st = state(Some(&[("blocked.example", false)]));
        let r = st.handle(&query("www.blocked.example", false), false, None).unwrap();
        assert_eq!(r[3] & 0xf, 3);
    }
    #[test]
    fn prev_index_is_used_when_the_current_one_is_broken() {
        let st = state(Some(&[("old.example", false)]));
        let path = st.cfg.index.clone();
        std::fs::rename(&path, format!("{}.prev", path)).unwrap();
        std::fs::write(&path, b"garbage").unwrap();
        let st2 = State::new(Config { listen: String::new(), index: path, upstreams: vec!["127.0.0.1:9".parse().unwrap()], cache_size: 0, test_domain: None, workers: 1 }).unwrap();
        let r = st2.handle(&query("x.old.example", false), false, None).unwrap();
        assert_eq!(r[3] & 0xf, 3);
    }
}
