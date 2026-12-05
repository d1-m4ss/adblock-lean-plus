//! Index file v1 and the name hash. Layout (little endian):
//!   0  magic "ABLIDX1\0" (8)   8  version u32   12 flags u32 (bit0: whitelist mode = default deny)
//!   16 count u64   24 checksum u64 (FNV-1a/64 over the key array bytes)   32 hash id u64   40..64 reserved (zero)
//!   64 count x u64 keys, sorted ascending. key = hash & !1 | type (0 = block, 1 = allow exception).
pub const MAGIC: &[u8; 8] = b"ABLIDX1\0";
pub const VERSION: u32 = 1;
pub const HASH_ID: u64 = 1; // FNV-1a over wire-format labels + splitmix-style finalizer
pub const HEADER: usize = 64;
pub const FLAG_WHITELIST: u32 = 1;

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

pub fn checksum(b: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &c in b {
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
    out.extend_from_slice(&checksum(&body).to_le_bytes());
    out.extend_from_slice(&HASH_ID.to_le_bytes());
    out.resize(HEADER, 0);
    out.extend_from_slice(&body);
    let tmp = format!("{}.tmp", path);
    std::fs::write(&tmp, &out)?;
    std::fs::rename(&tmp, path)
}

/// Verifies header, version, size and checksum; returns (flags, keys).
pub fn read(path: &str) -> Result<(u32, Vec<u64>), String> {
    let b = std::fs::read(path).map_err(|e| e.to_string())?;
    if b.len() < HEADER || &b[..8] != MAGIC {
        return Err("bad magic".into());
    }
    let u32at = |o: usize| u32::from_le_bytes(b[o..o + 4].try_into().unwrap());
    let u64at = |o: usize| u64::from_le_bytes(b[o..o + 8].try_into().unwrap());
    if u32at(8) != VERSION || u64at(32) != HASH_ID {
        return Err("unsupported version or hash".into());
    }
    let n = u64at(16) as usize;
    if b.len() != HEADER + n * 8 {
        return Err("bad size".into());
    }
    if checksum(&b[HEADER..]) != u64at(24) {
        return Err("bad checksum".into());
    }
    let keys = (0..n).map(|i| u64at(HEADER + i * 8)).collect();
    Ok((u32at(12), keys))
}
