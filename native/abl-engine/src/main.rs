mod build;
mod index;
mod part;

use std::io::{Read, Write};

fn usage() -> ! {
    eprintln!("usage: abl-engine part --format raw|hosts|adguard [--ipv4] --stats FILE [--rogue FILE] [--allow FILE --imp FILE --skip FILE]  < in > out");
    std::process::exit(64)
}

fn write_lines(path: &str, l: &[Vec<u8>]) -> std::io::Result<()> {
    if l.is_empty() {
        return Ok(());
    }
    let mut f = std::fs::File::create(path)?;
    for x in l {
        f.write_all(x)?;
        f.write_all(b"\n")?;
    }
    Ok(())
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    match a.get(1).map(|s| s.as_str()) {
        Some("part") => {}
        Some("build") => return cmd_build(&a),
        Some("keys") => return cmd_keys(&a),
        Some("dump") => return cmd_dump(&a),
        _ => usage(),
    }
    let (mut fmt, mut ipv4) = (part::Format::Raw, false);
    let (mut stats, mut rogue, mut allow, mut imp, mut skip) = (None, None, None, None, None);
    let mut i = 2;
    while i < a.len() {
        let v = a.get(i + 1).cloned();
        match a[i].as_str() {
            "--format" => {
                fmt = match v.as_deref() {
                    Some("raw") => part::Format::Raw,
                    Some("hosts") => part::Format::Hosts,
                    Some("adguard") => part::Format::Adguard,
                    _ => usage(),
                };
                i += 2;
            }
            "--ipv4" => {
                ipv4 = true;
                i += 1;
            }
            "--stats" => { stats = v; i += 2 }
            "--rogue" => { rogue = v; i += 2 }
            "--allow" => { allow = v; i += 2 }
            "--imp" => { imp = v; i += 2 }
            "--skip" => { skip = v; i += 2 }
            _ => usage(),
        }
    }
    let Some(stats) = stats else { usage() };
    let mut input = Vec::new();
    if std::io::stdin().read_to_end(&mut input).is_err() {
        std::process::exit(1);
    }
    let r = part::run(&input, fmt, ipv4);
    let io = || -> std::io::Result<()> {
        std::io::stdout().write_all(&r.out)?;
        std::fs::write(&stats, format!("{} {}\n", r.words, r.bytes))?;
        if let (Some(p), Some(x)) = (&rogue, &r.rogue) {
            let mut b = x.clone();
            // sed prints the element with the newline state of the input line: none for a last line without one
            if r.rogue_has_nl {
                b.push(b'\n');
            }
            std::fs::write(p, b)?;
        }
        if let Some((al, im, sk)) = &r.adg {
            if let Some(p) = &allow { write_lines(p, al)?; }
            if let Some(p) = &imp { write_lines(p, im)?; }
            if let Some(p) = &skip { std::fs::write(p, format!("{}\n", sk))?; }
        }
        Ok(())
    };
    if io().is_err() {
        std::process::exit(1);
    }
}

// abl-engine build --out F --proc-dir D [--dedup] [--whitelist] [--test-domains "a b"] [--local-blocklist F]
//   --block IDX:FILE[:IMPFILE] ... --allow IDX:FILE ... --adg-allow FILE ...
fn cmd_build(a: &[String]) {
    let mut b = build::Args { out: String::new(), proc_dir: String::new(), dedup: false, whitelist: false, test_domains: vec![],
        local_blocklist: None, block: vec![], allow: vec![], adg_allow: vec![] };
    let mut i = 2;
    while i < a.len() {
        let v = a.get(i + 1).cloned().unwrap_or_default();
        match a[i].as_str() {
            "--out" => { b.out = v; i += 2 }
            "--proc-dir" => { b.proc_dir = v; i += 2 }
            "--dedup" => { b.dedup = true; i += 1 }
            "--whitelist" => { b.whitelist = true; i += 1 }
            "--test-domains" => { b.test_domains = v.split_whitespace().map(String::from).collect(); i += 2 }
            "--local-blocklist" => { b.local_blocklist = Some(v); i += 2 }
            "--block" => {
                let p: Vec<&str> = v.splitn(3, ':').collect();
                if p.len() < 2 { usage() }
                b.block.push((p[0].to_string(), p[1].to_string(), p.get(2).map(|s| s.to_string())));
                i += 2
            }
            "--allow" => {
                let p: Vec<&str> = v.splitn(2, ':').collect();
                if p.len() < 2 { usage() }
                b.allow.push((p[0].to_string(), p[1].to_string()));
                i += 2
            }
            "--adg-allow" => { b.adg_allow.push(v); i += 2 }
            _ => usage(),
        }
    }
    if b.out.is_empty() || b.proc_dir.is_empty() { usage() }
    match build::run(&b) {
        Ok(s) => println!("entries {} block {} allow {}", s.entries, s.block_cnt, s.allow_cnt),
        Err(e) => { eprintln!("build failed: {}", e); std::process::exit(2) }
    }
}

// abl-engine keys block|allow < names: prints the sorted keys (with the type bit) of the names, for the differential test
fn cmd_keys(a: &[String]) {
    let t: u64 = if a.get(2).map(|s| s.as_str()) == Some("allow") { 1 } else { 0 };
    let mut b = Vec::new();
    let _ = std::io::stdin().read_to_end(&mut b);
    let mut v: Vec<u64> = b.split(|&c| c == b'\n').filter(|l| !l.is_empty()).map(|l| index::key(l) | t).collect();
    v.sort_unstable();
    v.dedup();
    for k in v { println!("{:016x}", k); }
}

fn cmd_dump(a: &[String]) {
    match index::read(a.get(2).map(|s| s.as_str()).unwrap_or("")) {
        Ok((flags, keys)) => {
            eprintln!("flags {} entries {}", flags, keys.len());
            for k in keys { println!("{:016x}", k); }
        }
        Err(e) => { eprintln!("index error: {}", e); std::process::exit(3) }
    }
}
