//! Index file v1 and the name hash. Layout (little endian):
//!   0  magic "ABLIDX1\0" (8)   8  version u32   12 flags u32 (bit0: whitelist mode = default deny)
//!   16 count u64   24 checksum u64 (FNV-1a/64 over header bytes 0..24 and 32..64, then the key array)   32 hash id u64   40..64 reserved (zero)
//!   64 count x u64 keys, sorted ascending. key = hash & !1 | type (0 = block, 1 = allow exception).
pub const MAGIC: &[u8; 8] = b"ABLIDX1\0";
pub const VERSION: u32 = 1;
pub const HASH_ID: u64 = 1; // FNV-1a over wire-format labels + splitmix-style finalizer
pub const HEADER: usize = 64;
pub const FLAG_WHITELIST: u32 = 1;
pub const FLAG_WILDCARD: u32 = 2; // some block entries are `*.d` (strict subdomains of d only), as dnsmasq's local=/*.d/

/// Hash of a name given as dotted text (no trailing dot, already lower case): labels in wire format (length byte + bytes).
pub fn name_hash(name: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for lab in name.split(|&c| c == b'.') {
        h ^= lab.len() as u8 as u64;
        h = h.wrapping_mul(0x100000001b3);
        for &c in lab {
            h ^= c as u64;
            h = h.wrapping_mul(0x100000001b3);
        }
    }
    h ^= h >> 32;
    h = h.wrapping_mul(0x9e3779b97f4a7c15);
    h ^= h >> 29;
    h
}
/// Key with the type bit cleared; 0 is reserved.
pub fn key(name: &[u8]) -> u64 {
    let k = name_hash(name) & !1;
    if k == 0 { 2 } else { k }
}

fn full_checksum(head: &[u8], body: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &c in head[..24].iter().chain(head[32..HEADER].iter()).chain(body.iter()) {
        h ^= c as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

pub fn write(path: &str, flags: u32, keys: &[u64]) -> std::io::Result<()> {
    let mut body = Vec::with_capacity(keys.len() * 8);
    for k in keys {
        body.extend_from_slice(&k.to_le_bytes());
    }
    let mut out = Vec::with_capacity(HEADER + body.len());
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&VERSION.to_le_bytes());
    out.extend_from_slice(&flags.to_le_bytes());
    out.extend_from_slice(&(keys.len() as u64).to_le_bytes());
    out.extend_from_slice(&[0u8; 8]); // checksum, filled below
    out.extend_from_slice(&HASH_ID.to_le_bytes());
    out.resize(HEADER, 0);
    let sum = full_checksum(&out, &body);
    out[24..32].copy_from_slice(&sum.to_le_bytes());
    out.extend_from_slice(&body);
    let tmp = format!("{}.tmp", path);
    std::fs::write(&tmp, &out)?;
    // the last good index stays as `.prev` (a hard link: no copy, and it survives the rename below)
    if std::path::Path::new(path).exists() && verify(path).is_ok() {
        let prev = format!("{}.prev", path);
        let ptmp = format!("{}.prev.tmp", path);
        let _ = std::fs::remove_file(&ptmp);
        if std::fs::hard_link(path, &ptmp).or_else(|_| std::fs::copy(path, &ptmp).map(|_| ())).is_ok() {
            let _ = std::fs::rename(&ptmp, &prev);
        }
    }
    std::fs::rename(&tmp, path)
}

/// Companion file `<index>.src`: which list each key of the index came from. Layout (little endian):
///   0 magic "ABLSRC1\0" (8)  8 checksum of the index it belongs to u64  16 count u64 (= keys of the index)  24 offset of the bytes u32
///   28 names: u8 n, then n x (u8 length, bytes)  at <offset>: count x u8, the list number of key i (1-based into the names, 0: none)
pub const SRC_MAGIC: &[u8; 8] = b"ABLSRC1\0";

pub fn write_src(path: &str, sum: u64, names: &[String], bytes: &[u8]) -> std::io::Result<()> {
    let mut out: Vec<u8> = Vec::with_capacity(64 + bytes.len());
    out.extend_from_slice(SRC_MAGIC);
    out.extend_from_slice(&sum.to_le_bytes());
    out.extend_from_slice(&(bytes.len() as u64).to_le_bytes());
    out.extend_from_slice(&[0u8; 4]);
    out.push(names.len().min(255) as u8);
    for n in names.iter().take(255) {
        let b = &n.as_bytes()[..n.len().min(255)];
        out.push(b.len() as u8);
        out.extend_from_slice(b);
    }
    let off = out.len() as u32;
    out[24..28].copy_from_slice(&off.to_le_bytes());
    out.extend_from_slice(bytes);
    let tmp = format!("{}.tmp", path);
    std::fs::write(&tmp, &out)?;
    std::fs::rename(&tmp, path)
}

/// Opens a companion file for an index with `sum` and `count` keys: (file, offset of the bytes, list names). None when it is missing
/// or belongs to another index.
pub fn open_src(path: &str, sum: u64, count: usize) -> Option<(std::fs::File, u64, Vec<String>)> {
    use std::io::Read;
    let mut f = std::fs::File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    let mut h = [0u8; 28];
    f.read_exact(&mut h).ok()?;
    let off = u32::from_le_bytes(h[24..28].try_into().ok()?) as u64;
    if &h[..8] != SRC_MAGIC || u64::from_le_bytes(h[8..16].try_into().ok()?) != sum || u64::from_le_bytes(h[16..24].try_into().ok()?) != count as u64 || off < 29 || off.checked_add(count as u64)? != len {
        return None;
    }
    let mut rest = vec![0u8; (off - 28) as usize];
    f.read_exact(&mut rest).ok()?;
    let n = rest[0] as usize;
    let mut names = Vec::new();
    let mut p = 1;
    for _ in 0..n {
        let l = *rest.get(p)? as usize;
        names.push(String::from_utf8_lossy(rest.get(p + 1..p + 1 + l)?).into_owned());
        p += 1 + l;
    }
    if p != rest.len() {
        return None;
    }
    Some((f, off, names))
}

fn fnv(mut h: u64, b: &[u8]) -> u64 {
    for &c in b {
        h ^= c as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

/// Verifies header, version, size, checksum and ordering; returns (flags, keys). The file is read in chunks straight
/// into the key vector, so the peak is the vector itself (no second copy of the file).
pub fn read(path: &str) -> Result<(u32, Vec<u64>), String> {
    scan(path, true).map(|(f, _, k)| (f, k))
}

/// like `read`, plus the checksum of the file (it names the index: `abl-engine sum`, `reload --expect`)
pub fn read_sum(path: &str) -> Result<(u32, u64, Vec<u64>), String> {
    scan(path, true)
}

/// header, checksum and ordering checked without keeping the keys
/// checksum of a verified file
pub fn sum(path: &str) -> Result<u64, String> {
    scan(path, false).map(|(_, s, _)| s)
}

pub fn verify(path: &str) -> Result<(), String> {
    scan(path, false).map(|_| ())
}

fn scan(path: &str, keep: bool) -> Result<(u32, u64, Vec<u64>), String> {
    use std::io::Read;
    let mut f = std::fs::File::open(path).map_err(|e| e.to_string())?;
    let flen = f.metadata().map_err(|e| e.to_string())?.len();
    let mut head = [0u8; HEADER];
    if flen < HEADER as u64 || f.read_exact(&mut head).is_err() || &head[..8] != MAGIC {
        return Err("bad magic".into());
    }
    let u32at = |o: usize| u32::from_le_bytes(head[o..o + 4].try_into().unwrap());
    let u64at = |o: usize| u64::from_le_bytes(head[o..o + 8].try_into().unwrap());
    if u32at(8) != VERSION || u64at(32) != HASH_ID {
        return Err("unsupported version or hash".into());
    }
    let n = u64at(16);
    let body_len = flen - HEADER as u64;
    if body_len % 8 != 0 || n != body_len / 8 {
        return Err("bad size".into());
    }
    if u32at(12) & !(FLAG_WHITELIST | FLAG_WILDCARD) != 0 || head[40..HEADER].iter().any(|&x| x != 0) {
        return Err("unknown flags".into());
    }
    let mut h = fnv(fnv(0xcbf29ce484222325, &head[..24]), &head[32..HEADER]);
    let mut keys: Vec<u64> = Vec::with_capacity(if keep { n as usize } else { 0 });
    let mut buf = vec![0u8; 64 * 1024];
    let mut left = body_len as usize;
    let mut last = 0u64;
    let mut seen_one = false;
    while left > 0 {
        let take = left.min(buf.len());
        f.read_exact(&mut buf[..take]).map_err(|e| e.to_string())?;
        h = fnv(h, &buf[..take]);
        for c in buf[..take].chunks_exact(8) {
            let k = u64::from_le_bytes(c.try_into().unwrap());
            if seen_one && k <= last {
                return Err("keys not sorted or not unique".into());
            }
            last = k;
            seen_one = true;
            if keep {
                keys.push(k);
            }
        }
        left -= take;
    }
    if h != u64at(24) {
        return Err("bad checksum".into());
    }
    Ok((u32at(12), h, keys))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn tmp(n: &str) -> String { format!("{}/abl-idx-test-{}-{}", std::env::temp_dir().display(), std::process::id(), n) }
    #[test]
    fn roundtrip_and_corruption() {
        let p = tmp("a");
        let keys = vec![2u64, 4, 7, 100];
        write(&p, 0, &keys).unwrap();
        assert_eq!(read(&p).unwrap(), (0, keys.clone()));
        let good = std::fs::read(&p).unwrap();
        // every single-bit flip of the header and a sample of the body must be rejected, never panic
        for byte in 0..good.len() {
            for bit in 0..8 {
                let mut b = good.clone();
                b[byte] ^= 1 << bit;
                std::fs::write(&p, &b).unwrap();
                assert!(read(&p).is_err(), "flip byte {} bit {} accepted", byte, bit);
            }
        }
        // truncated, empty, extended
        for len in [0usize, 10, 63, 64, 70, good.len() - 1] {
            std::fs::write(&p, &good[..len]).unwrap();
            assert!(read(&p).is_err());
        }
        let mut ext = good.clone();
        ext.extend_from_slice(&[0; 8]);
        std::fs::write(&p, &ext).unwrap();
        assert!(read(&p).is_err());
        let _ = std::fs::remove_file(&p);
    }
    #[test]
    fn companion_belongs_to_one_index() {
        let p = tmp("c");
        let sp = format!("{}.src", p);
        write_src(&sp, 77, &["a:one".to_string(), "b:two".to_string()], &[1, 2, 0]).unwrap();
        let (f, off, names) = open_src(&sp, 77, 3).unwrap();
        assert_eq!((names, off + 3), (vec!["a:one".to_string(), "b:two".to_string()], std::fs::metadata(&sp).unwrap().len()));
        drop(f);
        assert!(open_src(&sp, 78, 3).is_none(), "other index");
        assert!(open_src(&sp, 77, 4).is_none(), "other count");
        assert!(open_src(&format!("{}.none", p), 77, 3).is_none());
        let good = std::fs::read(&sp).unwrap();
        std::fs::write(&sp, &good[..good.len() - 1]).unwrap();
        assert!(open_src(&sp, 77, 3).is_none(), "truncated");
        let _ = std::fs::remove_file(&sp);
    }
    #[test]
    fn unsorted_rejected() {
        let p = tmp("b");
        write(&p, 0, &[5, 3]).unwrap();
        assert!(read(&p).is_err());
        let _ = std::fs::remove_file(&p);
    }
}
