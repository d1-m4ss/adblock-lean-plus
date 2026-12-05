// Stage-0 probe tool (std only): echo = UDP DNS stub that logs EDNS options; fwd = minimal UDP forwarder;
// bench = sequential query latency client.  dnstool echo <bind> | fwd <bind> <upstream> | bench <target> <n>
use std::io::{Read, Write};
use std::net::{TcpStream, UdpSocket};
use std::time::{Duration, Instant};

fn skip_name(b: &[u8], mut i: usize) -> Option<usize> {
    loop {
        let l = *b.get(i)? as usize;
        if l == 0 { return Some(i + 1); }
        if l & 0xc0 == 0xc0 { return Some(i + 2); }
        i += 1 + l;
    }
}

// returns (end of question, qtype, edns options as (code,len))
fn parse(b: &[u8]) -> Option<(usize, u16, Vec<(u16, u16)>)> {
    if b.len() < 12 { return None; }
    let an = u16::from_be_bytes([b[6], b[7]]) as usize + u16::from_be_bytes([b[8], b[9]]) as usize;
    let ar = u16::from_be_bytes([b[10], b[11]]) as usize;
    let mut i = skip_name(b, 12)?;
    let qt = u16::from_be_bytes([*b.get(i)?, *b.get(i + 1)?]);
    i += 4;
    let qend = i;
    let mut opts = vec![];
    for k in 0..an + ar {
        i = skip_name(b, i)?;
        let t = u16::from_be_bytes([*b.get(i)?, *b.get(i + 1)?]);
        let rl = u16::from_be_bytes([*b.get(i + 8)?, *b.get(i + 9)?]) as usize;
        i += 10;
        if t == 41 && k >= an {
            let mut j = i;
            while j + 4 <= i + rl {
                let c = u16::from_be_bytes([b[j], b[j + 1]]);
                let l = u16::from_be_bytes([b[j + 2], b[j + 3]]);
                opts.push((c, l));
                j += 4 + l as usize;
            }
        }
        i += rl;
    }
    Some((qend, qt, opts))
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    match a.get(1).map(|s| s.as_str()) {
        Some("echo") => {
            let s = UdpSocket::bind(&a[2]).unwrap();
            let mut buf = [0u8; 4096];
            loop {
                let (n, from) = s.recv_from(&mut buf).unwrap();
                let q = &buf[..n];
                if let Some((qend, qt, opts)) = parse(q) {
                    eprintln!("q type={} edns_opts={:?}", qt, opts);
                    let mut r = q[..qend].to_vec();
                    r[2] = 0x81; r[3] = 0x80;
                    r[6] = 0; r[7] = if qt == 1 { 1 } else { 0 }; r[8] = 0; r[9] = 0; r[10] = 0; r[11] = 0;
                    if qt == 1 { r.extend_from_slice(&[0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 1, 2, 3, 4]); }
                    let _ = s.send_to(&r, from);
                } else if n >= 12 {
                    // unparsable query: answer FORMERR so that a caller never waits for a timeout
                    let mut r = q[..12].to_vec();
                    r[2] = 0x80; r[3] = 1;
                    for x in &mut r[4..12] { *x = 0; }
                    let _ = s.send_to(&r, from);
                }
            }
        }
        Some("fwd") => {
            let s = UdpSocket::bind(&a[2]).unwrap();
            let up = UdpSocket::bind("127.0.0.1:0").unwrap();
            up.connect(&a[3]).unwrap();
            up.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let mut buf = [0u8; 4096];
            let mut rb = [0u8; 4096];
            loop {
                let (n, from) = s.recv_from(&mut buf).unwrap();
                up.send(&buf[..n]).unwrap();
                if let Ok(m) = up.recv(&mut rb) { let _ = s.send_to(&rb[..m], from); }
            }
        }
        Some("bench") => {
            let n: usize = a[3].parse().unwrap();
            let s = UdpSocket::bind("127.0.0.1:0").unwrap();
            s.connect(&a[2]).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let mut lat = vec![];
            let mut fails = 0;
            let mut rb = [0u8; 4096];
            for i in 0..n {
                let name = format!("t{}x{}", i, n);
                let mut q = vec![(i >> 8) as u8, i as u8, 1, 0, 0, 1, 0, 0, 0, 0, 0, 1];
                q.push(name.len() as u8);
                q.extend_from_slice(name.as_bytes());
                q.extend_from_slice(&[4, b't', b'e', b's', b't', 0, 0, 1, 0, 1]);
                q.extend_from_slice(&[0, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 0]); // OPT udp=4096
                let t = Instant::now();
                s.send(&q).unwrap();
                match s.recv(&mut rb) { Ok(_) => lat.push(t.elapsed().as_micros() as u64), Err(_) => fails += 1 }
            }
            lat.sort_unstable();
            let p = |x: f64| lat[((lat.len() as f64 - 1.0) * x) as usize];
            println!("n={} fails={} p50={}us p90={}us p99={}us mean={}us", n, fails, p(0.5), p(0.9), p(0.99), lat.iter().sum::<u64>() / lat.len() as u64);
        }
        Some("corpus") => {
            // dnstool corpus <targetA> <targetB> <names file>: same question to both, compares rcode, answer count, first A record
            let names = std::fs::read_to_string(&a[4]).unwrap();
            let mk = |t: &str| {
                let s = UdpSocket::bind("127.0.0.1:0").unwrap();
                s.connect(t).unwrap();
                s.set_read_timeout(Some(Duration::from_millis(2000))).unwrap();
                s
            };
            let (sa, sb) = (mk(&a[2]), mk(&a[3]));
            let (mut n, mut diff, mut shown) = (0u64, 0u64, 0);
            let mut hist: std::collections::BTreeMap<String, u64> = std::collections::BTreeMap::new();
            let one = |s: &UdpSocket, name: &str| -> String {
                let mut q = vec![0xab, 0xcd, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
                for l in name.split('.') {
                    q.push(l.len() as u8);
                    q.extend_from_slice(l.as_bytes());
                }
                q.extend_from_slice(&[0, 0, 1, 0, 1]);
                s.send(&q).unwrap();
                let mut r = [0u8; 2048];
                match s.recv(&mut r) {
                    Ok(k) if k >= 12 => {
                        let an = u16::from_be_bytes([r[6], r[7]]);
                        let tail = if an > 0 && k >= 4 { format!("{:?}", &r[k - 4..k]) } else { String::new() };
                        format!("rcode={} an={} {}", r[3] & 0xf, an, tail)
                    }
                    _ => "timeout".into(),
                }
            };
            for name in names.lines().filter(|l| !l.is_empty()) {
                let (x, y) = (one(&sa, name), one(&sb, name));
                n += 1;
                *hist.entry(x.split(' ').next().unwrap_or("").to_string()).or_insert(0) += 1;
                if x != y {
                    diff += 1;
                    if shown < 20 {
                        println!("DIFF {}: A[{}] B[{}]", name, x, y);
                        shown += 1;
                    }
                }
            }
            println!("filter answers by rcode: {:?}", hist);
            println!("corpus queries={} different={}", n, diff);
        }
        Some("probe") => {
            // dnstool probe <target> <name> <secs> <interval_ms> <want_rcode>: counts answers with another rcode and timeouts
            let secs: u64 = a[4].parse().unwrap();
            let iv: u64 = a[5].parse().unwrap();
            let want: u8 = a[6].parse().unwrap();
            let s = UdpSocket::bind("127.0.0.1:0").unwrap();
            s.connect(&a[2]).unwrap();
            s.set_read_timeout(Some(Duration::from_millis(1000))).unwrap();
            let mut q = vec![0x55, 0x66, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
            for l in a[3].split('.') {
                q.push(l.len() as u8);
                q.extend_from_slice(l.as_bytes());
            }
            q.extend_from_slice(&[0, 0, 1, 0, 1]);
            let (mut n, mut wrong, mut lost) = (0u64, 0u64, 0u64);
            let end = Instant::now() + Duration::from_secs(secs);
            let mut r = [0u8; 2048];
            while Instant::now() < end {
                s.send(&q).unwrap();
                n += 1;
                match s.recv(&mut r) {
                    Ok(k) if k >= 12 => if r[3] & 0xf != want { wrong += 1 },
                    _ => lost += 1,
                }
                std::thread::sleep(Duration::from_millis(iv));
            }
            println!("probe n={} wrong_rcode={} lost={}", n, wrong, lost);
        }
        Some("trickle") => {
            // dnstool trickle <tcp target> <interval_ms>: one byte per interval until the server closes; prints "closed after N ms"
            let iv: u64 = a[3].parse().unwrap();
            let mut c = TcpStream::connect(&a[2]).unwrap();
            c.set_read_timeout(Some(Duration::from_millis(20))).unwrap();
            let t = Instant::now();
            let mut b = [0u8; 16];
            loop {
                if c.write_all(&[0]).is_err() {
                    break;
                }
                let until = Instant::now() + Duration::from_millis(iv);
                let mut closed = false;
                while Instant::now() < until {
                    match c.read(&mut b) {
                        Ok(0) => { closed = true; break; }
                        Ok(_) => {}
                        Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => {}
                        Err(_) => { closed = true; break; }
                    }
                }
                if closed || t.elapsed() > Duration::from_secs(90) {
                    break;
                }
            }
            println!("closed after {} ms", t.elapsed().as_millis());
        }
        Some("ask") => {
            // dnstool ask <target> <name> [timeout_ms]: prints "rcode=N ms=M" or "timeout ms=M"
            let to: u64 = a.get(4).and_then(|x| x.parse().ok()).unwrap_or(3000);
            let s = UdpSocket::bind("127.0.0.1:0").unwrap();
            s.connect(&a[2]).unwrap();
            s.set_read_timeout(Some(Duration::from_millis(to))).unwrap();
            let mut q = vec![0xab, 0xcd, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
            for l in a[3].split('.') {
                q.push(l.len() as u8);
                q.extend_from_slice(l.as_bytes());
            }
            q.extend_from_slice(&[0, 0, 1, 0, 1]);
            if a.get(5).map(|x| x.as_str()) == Some("ecs") {
                // EDNS Client Subnet 127.0.0.1/32, as dnsmasq's add-subnet would send
                q[11] = 1;
                q.extend_from_slice(&[0, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 12, 0, 8, 0, 8, 0, 1, 32, 0, 127, 0, 0, 1]);
            }
            let t = Instant::now();
            s.send(&q).unwrap();
            let mut r = [0u8; 4096];
            match s.recv(&mut r) {
                Ok(n) if n >= 12 => println!("rcode={} ms={}", r[3] & 0xf, t.elapsed().as_millis()),
                _ => println!("timeout ms={}", t.elapsed().as_millis()),
            }
        }
        Some("fuzz") => {
            // mutated and random packets at the target; counts answers; the caller then checks that the target still works
            let n: usize = a[3].parse().unwrap();
            let s = UdpSocket::bind("127.0.0.1:0").unwrap();
            s.connect(&a[2]).unwrap();
            s.set_read_timeout(Some(Duration::from_millis(2))).unwrap();
            let mut x: u64 = 0x2545F4914F6CDD1D;
            let mut next = move || { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x };
            let base: Vec<u8> = {
                let mut q = vec![0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 1, 3, b'w', b'w', b'w', 7, b'e', b'x', b'a', b'm', b'p', b'l', b'e', 3, b'c', b'o', b'm', 0, 0, 1, 0, 1];
                q.extend_from_slice(&[0, 0, 41, 0x10, 0, 0, 0, 0x80, 0, 0, 12, 0, 8, 0, 8, 0, 1, 0, 0, 1, 2, 3, 4]);
                q
            };
            let (mut got, mut rb) = (0u64, [0u8; 4096]);
            for _ in 0..n {
                let mut p = base.clone();
                match next() % 5 {
                    0 => { let l = (next() as usize) % (p.len() + 1); p.truncate(l); }
                    1 => { for _ in 0..(1 + next() % 4) { let i = (next() as usize) % p.len(); p[i] = next() as u8; } }
                    2 => { p = (0..(next() % 600)).map(|_| next() as u8).collect(); }
                    3 => { for _ in 0..(next() % 40) { p.push(next() as u8); } }
                    _ => { let i = 12 + (next() as usize) % 20; if i < p.len() { p[i] = 0xff; } }
                }
                let _ = s.send(&p);
                if s.recv(&mut rb).is_ok() { got += 1; }
            }
            println!("fuzz sent={} answered={}", n, got);
        }
        _ => eprintln!("usage: dnstool echo <bind> | fwd <bind> <upstream> | bench <target> <n>"),
    }
}
