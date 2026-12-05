//! Minimal DNS wire helpers for the filter: parse a query, build NXDOMAIN, strip client EDNS options, walk RRs.

pub const T_OPT: u16 = 41;

#[derive(Clone)]
pub struct Query {
    pub client: Option<std::net::IpAddr>, // the client address dnsmasq put into EDNS Client Subnet (add-subnet), if any
    pub id: u16,
    pub flags: u16,
    pub qname: Vec<u8>, // dotted, lower case, no trailing dot ("." for the root)
    pub qtype: u16,
    pub qclass: u16,
    pub qend: usize, // end of the question section in the packet
    pub opt: Option<Opt>,
}

#[derive(Clone, Copy)]
pub struct Opt {
    pub udp_size: u16,
    pub ttl: u32, // extended rcode, version, flags (DO)
}

fn be16(b: &[u8], i: usize) -> Option<u16> {
    Some(u16::from_be_bytes([*b.get(i)?, *b.get(i + 1)?]))
}

/// skips a (possibly compressed) name, returns the offset after it
pub fn skip_name(b: &[u8], mut i: usize) -> Option<usize> {
    loop {
        let l = *b.get(i)? as usize;
        if l == 0 {
            return Some(i + 1);
        }
        if l & 0xc0 == 0xc0 {
            b.get(i + 1)?;
            return Some(i + 2);
        }
        if l & 0xc0 != 0 {
            return None;
        }
        i += 1 + l;
    }
}

pub fn parse_query(b: &[u8]) -> Option<Query> {
    if b.len() < 12 {
        return None;
    }
    let flags = be16(b, 2)?;
    if flags & 0x8000 != 0 || (flags >> 11) & 0xf != 0 || be16(b, 4)? != 1 || be16(b, 6)? != 0 || be16(b, 8)? != 0 {
        return None; // response, non-QUERY opcode, not exactly one question
    }
    let ar = be16(b, 10)? as usize;
    let mut i = 12;
    let mut name = Vec::new();
    loop {
        let l = *b.get(i)? as usize;
        i += 1;
        if l == 0 {
            break;
        }
        if l > 63 {
            return None; // no compression in a question
        }
        if !name.is_empty() {
            name.push(b'.');
        }
        let lab = b.get(i..i + l)?;
        if lab.contains(&b'.') {
            return None; // would be read as two labels by the index and the cache key
        }
        name.extend(lab.iter().map(|c| c.to_ascii_lowercase()));
        i += l;
        if name.len() > 253 {
            return None;
        }
    }
    if name.is_empty() {
        name.push(b'.');
    }
    let qtype = be16(b, i)?;
    let qclass = be16(b, i + 2)?;
    let qend = i + 4;
    let mut opt = None;
    let mut client = None;
    let mut j = qend;
    for _ in 0..ar {
        j = skip_name(b, j)?;
        let t = be16(b, j)?;
        let cls = be16(b, j + 2)?;
        let ttl = u32::from_be_bytes([*b.get(j + 4)?, *b.get(j + 5)?, *b.get(j + 6)?, *b.get(j + 7)?]);
        let rl = be16(b, j + 8)? as usize;
        let rd = j + 10;
        j = rd + rl;
        if j > b.len() {
            return None;
        }
        if t == T_OPT {
            opt = Some(Opt { udp_size: cls, ttl });
            client = ecs_client(&b[rd..j]).or(client);
        }
    }
    Some(Query { id: be16(b, 0)?, flags, qname: name, qtype, qclass, qend, opt, client })
}

/// client address from an EDNS Client Subnet option (code 8) in OPT rdata
fn ecs_client(rd: &[u8]) -> Option<std::net::IpAddr> {
    let mut i = 0;
    while i + 4 <= rd.len() {
        let code = u16::from_be_bytes([rd[i], rd[i + 1]]);
        let len = u16::from_be_bytes([rd[i + 2], rd[i + 3]]) as usize;
        let o = rd.get(i + 4..i + 4 + len)?;
        if code == 8 && o.len() >= 4 && o[2] > 0 {
            let fam = u16::from_be_bytes([o[0], o[1]]);
            let a = &o[4..];
            return match fam {
                1 if a.len() <= 4 => {
                    let mut x = [0u8; 4];
                    x[..a.len()].copy_from_slice(a);
                    Some(std::net::IpAddr::from(x))
                }
                2 if a.len() <= 16 => {
                    let mut x = [0u8; 16];
                    x[..a.len()].copy_from_slice(a);
                    Some(std::net::IpAddr::from(x))
                }
                _ => None,
            };
        }
        i += 4 + len;
    }
    None
}

/// FORMERR for a packet that looks like a query but does not parse (nobody waits for a timeout)
pub fn formerr(pkt: &[u8]) -> Option<Vec<u8>> {
    if pkt.len() < 12 || pkt[2] & 0x80 != 0 {
        return None;
    }
    let mut r = pkt[..12].to_vec();
    r[2] = 0x80 | (pkt[2] & 0x01); // QR, RD echoed
    r[3] = 1;
    r[4..12].fill(0);
    Some(r)
}

fn opt_rr(out: &mut Vec<u8>, udp: u16, ttl: u32) {
    out.extend_from_slice(&[0, 0, 41]);
    out.extend_from_slice(&udp.to_be_bytes());
    out.extend_from_slice(&ttl.to_be_bytes());
    out.extend_from_slice(&[0, 0]);
}

/// The query forwarded upstream: header + question, then one OPT without options if the client had one
/// (client options such as ECS, MAC, cookies, padding are dropped); other additional records are dropped.
pub fn upstream_query(b: &[u8], q: &Query) -> Vec<u8> {
    let mut o = b[..q.qend].to_vec();
    o[10] = 0;
    o[11] = 0;
    if let Some(op) = q.opt {
        opt_rr(&mut o, op.udp_size.max(512).min(1232), op.ttl & 0x00ff_ffff);
        o[11] = 1;
    }
    o
}

/// NXDOMAIN, RA set, RD copied, no SOA; EDNS echoed as dnsmasq does (udp 1232, DO copied)
pub fn nxdomain(b: &[u8], q: &Query) -> Vec<u8> {
    let mut o = b[..q.qend].to_vec();
    o[2] = 0x80 | (b[2] & 0x01); // QR, opcode 0, RD copied
    o[3] = 0x80 | 3; // RA, rcode NXDOMAIN
    o[6..10].copy_from_slice(&[0, 0, 0, 0]);
    o[10] = 0;
    o[11] = 0;
    if let Some(op) = q.opt {
        let _ = op; // dnsmasq echoes udp 1232 and does not copy the DO bit (compared in the VM)
        opt_rr(&mut o, 1232, 0);
        o[11] = 1;
    }
    o
}

pub fn servfail(b: &[u8], q: &Query) -> Vec<u8> {
    let mut o = nxdomain(b, q);
    o[3] = 0x80 | 2;
    o
}

/// Answer with a fixed address (the test domain): A 0.0.0.0 / AAAA ::, TTL 0; other types: empty NOERROR.
pub fn null_answer(b: &[u8], q: &Query) -> Vec<u8> {
    let mut o = b[..q.qend].to_vec();
    o[2] = 0x80 | (b[2] & 0x01);
    o[3] = 0x80;
    o[6..12].copy_from_slice(&[0; 6]);
    let rd = match q.qtype {
        1 => Some(4usize),
        28 => Some(16),
        _ => None,
    };
    if let Some(n) = rd {
        o[7] = 1;
        o.extend_from_slice(&[0xc0, 0x0c]);
        o.extend_from_slice(&q.qtype.to_be_bytes());
        o.extend_from_slice(&[0, 1, 0, 0, 0, 0]);
        o.extend_from_slice(&(n as u16).to_be_bytes());
        o.extend(std::iter::repeat(0).take(n));
    }
    o
}

pub struct RespInfo {
    pub rcode: u8,
    pub answers: usize,
    pub min_ttl: u32,
    pub neg_ttl: Option<u32>, // min(SOA TTL, SOA MINIMUM) for a negative answer (RFC 2308)
    pub offs: Vec<usize>,     // offsets of every TTL field outside OPT
}

pub fn response_info(b: &[u8]) -> Option<RespInfo> {
    if b.len() < 12 || b[2] & 0x80 == 0 {
        return None;
    }
    let rcode = b[3] & 0xf;
    let qd = be16(b, 4)? as usize;
    let an = be16(b, 6)? as usize;
    let rrs = an + be16(b, 8)? as usize;
    let ar = be16(b, 10)? as usize;
    let mut i = 12;
    for _ in 0..qd {
        i = skip_name(b, i)? + 4;
    }
    let mut min = u32::MAX;
    let mut offs = Vec::new();
    let mut neg: Option<u32> = None;
    for k in 0..rrs + ar {
        i = skip_name(b, i)?;
        let t = be16(b, i)?;
        let ttl_off = i + 4;
        let ttl = u32::from_be_bytes([*b.get(ttl_off)?, *b.get(ttl_off + 1)?, *b.get(ttl_off + 2)?, *b.get(ttl_off + 3)?]);
        let rl = be16(b, i + 8)? as usize;
        let end = i + 10 + rl;
        if end > b.len() {
            return None;
        }
        if t != T_OPT {
            offs.push(ttl_off);
        }
        if t != T_OPT && k < rrs {
            min = min.min(ttl);
            if t == 6 && k >= an && rl >= 4 {
                let m = u32::from_be_bytes([b[end - 4], b[end - 3], b[end - 2], b[end - 1]]);
                neg = Some(neg.map_or(ttl.min(m), |x: u32| x.min(ttl.min(m))));
            }
        }
        i = end;
    }
    Some(RespInfo { rcode, answers: an, min_ttl: if min == u32::MAX { 0 } else { min }, neg_ttl: neg, offs })
}

/// does the question section of `resp` equal the one of the query (case-insensitive)?
pub fn same_question(resp: &[u8], query: &[u8], qend: usize) -> bool {
    if resp.len() < qend || be16(resp, 4) != Some(1) {
        return false;
    }
    resp[12..qend].eq_ignore_ascii_case(&query[12..qend])
}

/// a response that does not fit the client's UDP size: header + question with TC set
pub fn truncated(resp: &[u8], qend: usize) -> Vec<u8> {
    let mut o = resp[..qend].to_vec();
    o[2] |= 0x02;
    o[6..12].copy_from_slice(&[0; 6]);
    o
}

#[cfg(test)]
mod tests {
    use super::*;
    fn q(name: &str, opt: bool) -> Vec<u8> {
        let mut p = vec![0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, opt as u8];
        for l in name.split('.') {
            p.push(l.len() as u8);
            p.extend_from_slice(l.as_bytes());
        }
        p.extend_from_slice(&[0, 0, 1, 0, 1]);
        if opt {
            p.extend_from_slice(&[0, 0, 41, 0x10, 0, 0, 0, 0x80, 0, 0, 12, 0, 8, 0, 8, 0, 1, 0, 0, 1, 2, 3, 4]);
            p[11] = 1;
        }
        p
    }
    #[test]
    fn parse_and_strip() {
        let b = q("Ads.Example.COM", true);
        let p = parse_query(&b).unwrap();
        assert_eq!(p.qname, b"ads.example.com");
        assert_eq!(p.qtype, 1);
        let u = upstream_query(&b, &p);
        // header 12 + question + OPT(11) without options (the ECS option of the client is gone)
        assert_eq!(u.len(), p.qend + 11);
        assert!(parse_query(&u).unwrap().opt.is_some());
        assert!(!u.windows(4).any(|w| w == [1, 2, 3, 4]));
    }
    #[test]
    fn nx() {
        let b = q("a.com", true);
        let p = parse_query(&b).unwrap();
        let r = nxdomain(&b, &p);
        assert_eq!(r[3] & 0xf, 3);
        assert_eq!(r[2] & 0x80, 0x80);
        assert_eq!(&r[6..10], &[0, 0, 0, 0]);
        assert_eq!(response_info(&r).unwrap().rcode, 3);
    }
    #[test]
    fn rejects_garbage() {
        assert!(parse_query(&[]).is_none());
        assert!(parse_query(&[0; 11]).is_none());
        let mut b = q("a.com", false);
        b[4] = 0;
        b[5] = 2;
        assert!(parse_query(&b).is_none());
        let mut c = q("a.com", false);
        c[12] = 200; // label length
        assert!(parse_query(&c).is_none());
        // truncated everywhere must never panic
        let g = q("some.example.org", true);
        for n in 0..g.len() {
            let _ = parse_query(&g[..n]);
        }
    }

    #[test]
    fn client_address_from_ecs() {
        let mut p = vec![0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 1, 1, b'a', 0, 0, 1, 0, 1];
        let opt = [0u8, 8, 0, 8, 0, 1, 32, 0, 10, 0, 0, 5]; // ECS: family 1, prefix 32, 10.0.0.5
        p.extend_from_slice(&[0, 0, 41, 0x10, 0, 0, 0, 0, 0]);
        p.extend_from_slice(&(opt.len() as u16).to_be_bytes());
        p.extend_from_slice(&opt);
        assert_eq!(parse_query(&p).unwrap().client, Some("10.0.0.5".parse().unwrap()));
        // the helper query carries ECS 1.2.3.4 with prefix 0: no usable address of a client, still parsed
        assert!(parse_query(&q("a.example", false)).unwrap().client.is_none());
        // the client address never goes upstream
        assert!(parse_query(&upstream_query(&p, &parse_query(&p).unwrap())).unwrap().client.is_none());
    }
}
