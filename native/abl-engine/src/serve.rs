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
}

struct CacheEnt {
    resp: Vec<u8>,
    at: Instant,
    ttl: u32,
    offs: Vec<usize>,
}

struct Cache {
    map: HashMap<(Vec<u8>, u16, u16, bool), CacheEnt>,
    order: VecDeque<(Vec<u8>, u16, u16, bool)>,
    cap: usize,
}

pub struct State {
    cfg: Config,
    idx: RwLock<Arc<Idx>>,
    ups: Vec<Upstream>,
    cache: Mutex<Cache>,
    pub ctr: Counters,
    tcp_conns: AtomicUsize,
}

fn load_index(path: &str) -> Result<Idx, String> {
    let (flags, keys) = index::read(path)?;
    Ok(Idx { flags, keys })
}

impl State {
    pub fn new(cfg: Config) -> Result<Arc<State>, String> {
        let idx = load_index(&cfg.index)?;
        let ups = cfg.upstreams.iter().map(|a| Upstream { addr: *a, ewma_us: AtomicU64::new(1000) }).collect();
        let cap = cfg.cache_size;
        Ok(Arc::new(State {
            cfg,
            idx: RwLock::new(Arc::new(idx)),
            ups,
            cache: Mutex::new(Cache { map: HashMap::new(), order: VecDeque::new(), cap }),
            ctr: Counters::default(),
            tcp_conns: AtomicUsize::new(0),
        }))
    }

    fn order(&self) -> Vec<usize> {
        let mut v: Vec<usize> = (0..self.ups.len()).collect();
        v.sort_by_key(|&i| self.ups[i].ewma_us.load(Relaxed));
        v
    }

    fn note(&self, i: usize, ok: bool, us: u64) {
        let u = &self.ups[i];
        let old = u.ewma_us.load(Relaxed);
        let new = if ok { (old * 7 + us) / 8 } else { (old + 2_000_000).min(10_000_000) };
        u.ewma_us.store(new, Relaxed);
    }

    fn cache_get(&self, q: &Query) -> Option<Vec<u8>> {
        let key = (q.qname.clone(), q.qtype, q.qclass, q.opt.map_or(false, |o| o.ttl & 0x8000 != 0));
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
        Some(r)
    }

    fn cache_put(&self, q: &Query, resp: &[u8]) {
        if self.cfg.cache_size == 0 {
            return;
        }
        let Some((rcode, min_ttl, offs)) = dns::response_info(resp) else { return };
        if (rcode != 0 && rcode != 3) || resp[2] & 0x02 != 0 {
            return; // only NOERROR and NXDOMAIN, never truncated answers
        }
        let ttl = if min_ttl == 0 && rcode == 3 { 30 } else { min_ttl.min(3600) };
        if ttl == 0 {
            return;
        }
        let key = (q.qname.clone(), q.qtype, q.qclass, q.opt.map_or(false, |o| o.ttl & 0x8000 != 0));
        if let Ok(mut c) = self.cache.lock() {
            if !c.map.contains_key(&key) {
                if c.map.len() >= c.cap {
                    if let Some(old) = c.order.pop_front() {
                        c.map.remove(&old);
                    }
                }
                c.order.push_back(key.clone());
            }
            c.map.insert(key, CacheEnt { resp: resp.to_vec(), at: Instant::now(), ttl, offs });
        }
    }

    fn forward_udp(&self, uq: &[u8], sock: &UdpSocket) -> Option<Vec<u8>> {
        let mut buf = [0u8; 4096];
        for i in self.order().into_iter().take(2) {
            let t = Instant::now();
            if sock.send_to(uq, self.ups[i].addr).is_err() {
                self.note(i, false, 0);
                continue;
            }
            loop {
                match sock.recv_from(&mut buf) {
                    Ok((n, from)) if from == self.ups[i].addr && n >= 12 && buf[..2] == uq[..2] => {
                        self.note(i, true, t.elapsed().as_micros() as u64);
                        return Some(buf[..n].to_vec());
                    }
                    Ok(_) => continue, // late or foreign packet
                    Err(_) => {
                        self.note(i, false, 0);
                        break;
                    }
                }
            }
        }
        None
    }

    fn forward_tcp(&self, uq: &[u8]) -> Option<Vec<u8>> {
        for i in self.order().into_iter().take(2) {
            let t = Instant::now();
            let r = (|| -> std::io::Result<Vec<u8>> {
                let mut s = TcpStream::connect_timeout(&self.ups[i].addr, Duration::from_millis(1500))?;
                s.set_read_timeout(Some(Duration::from_millis(3000)))?;
                s.set_write_timeout(Some(Duration::from_millis(1500)))?;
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
                Ok(r) if r.len() >= 12 && r[..2] == uq[..2] => {
                    self.note(i, true, t.elapsed().as_micros() as u64);
                    return Some(r);
                }
                _ => self.note(i, false, 0),
            }
        }
        None
    }

    /// One query -> one response (None: malformed, no answer is sent). `tcp`: client came over TCP.
    pub fn handle(&self, pkt: &[u8], tcp: bool, usock: Option<&UdpSocket>) -> Option<Vec<u8>> {
        self.ctr.total.fetch_add(1, Relaxed);
        let Some(q) = dns::parse_query(pkt) else {
            self.ctr.malformed.fetch_add(1, Relaxed);
            return None;
        };
        if let Some(t) = &self.cfg.test_domain {
            if q.qname == t.as_bytes() {
                return Some(dns::null_answer(pkt, &q));
            }
        }
        let idx = self.idx.read().ok()?.clone();
        if idx.verdict(&q.qname) == Verdict::Block {
            self.ctr.blocked.fetch_add(1, Relaxed);
            return Some(dns::nxdomain(pkt, &q));
        }
        if let Some(mut r) = self.cache_get(&q) {
            r[..2].copy_from_slice(&pkt[..2]);
            self.ctr.cached.fetch_add(1, Relaxed);
            return Some(r);
        }
        let uq = dns::upstream_query(pkt, &q);
        let resp = if tcp { self.forward_tcp(&uq) } else { usock.and_then(|s| self.forward_udp(&uq, s)) };
        match resp {
            Some(mut r) => {
                self.ctr.forwarded.fetch_add(1, Relaxed);
                self.cache_put(&q, &r);
                r[..2].copy_from_slice(&pkt[..2]);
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
    eprintln!("abl-engine serve: listening on {} with {} index keys", listen, st.idx.read().unwrap().keys.len());

    // index hot reload: a new valid file replaces the old one, a broken one is ignored
    {
        let st = st.clone();
        std::thread::spawn(move || {
            let mut last = mtime(&st.cfg.index);
            loop {
                std::thread::sleep(Duration::from_secs(2));
                let now = mtime(&st.cfg.index);
                if now.is_some() && now != last {
                    match load_index(&st.cfg.index) {
                        Ok(i) => {
                            eprintln!("abl-engine serve: index reloaded, {} keys", i.keys.len());
                            *st.idx.write().unwrap() = Arc::new(i);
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
                    if v > 20_000 {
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
                std::thread::spawn(move || {
                    let _ = tcp_conn(&st, c);
                    st.tcp_conns.fetch_sub(1, Relaxed);
                });
            }
        });
    }
    let mut hs = Vec::new();
    for _ in 0..workers {
        let st = st.clone();
        let us = usock.try_clone().map_err(|e| e.to_string())?;
        hs.push(std::thread::spawn(move || {
            let up = UdpSocket::bind("127.0.0.1:0").or_else(|_| UdpSocket::bind("0.0.0.0:0")).expect("upstream socket");
            let _ = up.set_read_timeout(Some(Duration::from_millis(1000)));
            let mut buf = [0u8; 4096];
            loop {
                let Ok((n, from)) = us.recv_from(&mut buf) else { continue };
                if let Some(r) = st.handle(&buf[..n], false, Some(&up)) {
                    let _ = us.send_to(&r, from);
                }
            }
        }));
    }
    for h in hs {
        let _ = h.join();
    }
    Ok(())
}

fn tcp_conn(st: &State, mut c: TcpStream) -> std::io::Result<()> {
    c.set_read_timeout(Some(Duration::from_secs(10)))?;
    c.set_write_timeout(Some(Duration::from_secs(5)))?;
    loop {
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
}
