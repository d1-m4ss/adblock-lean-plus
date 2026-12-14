mod atomic64;
mod build;
mod dns;
mod serve;
mod stats;
mod index;
mod names;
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
        Some("serve") => return cmd_serve(&a),
        Some("check") => return cmd_check(&a),
        Some("--api") => { println!("3"); return; } // what the shell scripts need: 3 = ctl reload/pause/resume, sum, build --canary, --upstreams-file, serve --pause-file
        Some("--version") | Some("version") => { println!("abl-engine {}", env!("CARGO_PKG_VERSION")); return; }
        Some("sum") => {
            match index::sum(a.get(2).map(|s| s.as_str()).unwrap_or("")) {
                Ok(s) => { println!("{:016x}", s); return; }
                Err(e) => { eprintln!("abl-engine sum: {}", e); std::process::exit(3) }
            }
        }
        Some("stats") | Some("ctl") => {
            if a.len() < 4 { usage() }
            match serve::stats_client(&a[2], &a[3..].join(" ")) {
                Ok(t) => { print!("{}", t); if t.starts_with("ERROR") { std::process::exit(2) } }
                Err(e) => { eprintln!("abl-engine stats: {}", e); std::process::exit(1) }
            }
            return;
        }
        Some("dump") => return cmd_dump(&a),
        Some("mkindex") => return cmd_mkindex(&a),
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
        local_blocklist: None, block: vec![], allow: vec![], adg_allow: vec![], canary: None, names: None };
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
            "--canary" => { b.canary = Some(v); i += 2 }
            "--names" => { b.names = Some(v); i += 2 }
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

// abl-engine mkindex OUT < names: an index of block entries from a list of names (tests, small setups)
fn cmd_mkindex(a: &[String]) {
    let Some(out) = a.get(2) else { usage() };
    let mut b = Vec::new();
    let _ = std::io::stdin().read_to_end(&mut b);
    // lines: "name" or "B name" (block), "A name" (allow exception, as in typed lists)
    let mut v: Vec<u64> = b
        .split(|&c| c == b'\n')
        .filter(|l| !l.is_empty())
        .map(|l| match l {
            [b'A', b' ', n @ ..] => index::key(n) | 1,
            [b'B', b' ', n @ ..] => index::key(n),
            n => index::key(n),
        })
        .collect();
    v.sort_unstable();
    v.dedup();
    let wild = b.split(|&c| c == b'\n').any(|l| l.starts_with(b"*.") || l.starts_with(b"B *."));
    if let Err(e) = index::write(out, if wild { index::FLAG_WILDCARD } else { 0 }, &v) {
        eprintln!("abl-engine mkindex: {}", e);
        std::process::exit(1);
    }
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

// abl-engine serve --listen 127.0.0.1:5359 --index F --upstream 127.0.0.1:5053 [--upstream ...] [--cache N] [--test-domain D] [--workers N]
fn cmd_serve(a: &[String]) {
    let mut c = serve::Config { listen: "127.0.0.1:5359".into(), index: String::new(), upstreams: vec![], cache_size: 4096, test_domain: None, workers: 4, stats: None, control: None, state: String::new(), leases: "/tmp/dhcp.leases".into(), marker: "/tmp/abl-engine.opening".into(), pause_file: String::new() };
    let mut i = 2;
    while i < a.len() {
        let v = a.get(i + 1).cloned().unwrap_or_default();
        match a[i].as_str() {
            "--listen" => c.listen = v,
            "--index" => c.index = v,
            "--upstream" => match v.parse::<std::net::SocketAddr>() { Ok(x) if x.ip().is_loopback() && x.is_ipv4() => c.upstreams.push(x), _ => { eprintln!("abl-engine serve: --upstream must be 127.x.x.x:port (the DoH proxies listen on loopback)"); usage() } },
            "--upstreams-file" => {
                // one loopback `ip:port` per line; `#` starts a comment
                let t = std::fs::read_to_string(&v).unwrap_or_else(|e| { eprintln!("abl-engine serve: {}: {}", v, e); std::process::exit(2) });
                for l in t.lines().map(|l| l.split('#').next().unwrap_or("").trim()).filter(|l| !l.is_empty()) {
                    match l.parse::<std::net::SocketAddr>() { Ok(x) if x.ip().is_loopback() && x.is_ipv4() => c.upstreams.push(x), _ => { eprintln!("abl-engine serve: {}: bad upstream '{}'", v, l); std::process::exit(2) } }
                }
                i += 2;
            }
            "--cache" => c.cache_size = v.parse().unwrap_or_else(|_| usage()),
            "--test-domain" => c.test_domain = Some(v),
            "--stats" => c.stats = match v.as_str() { "counts" | "log" => Some(v), "off" => None, _ => usage() },
            "--control" => c.control = Some(v),
            "--state" => c.state = v,
            "--leases" => c.leases = v,
            "--marker" => c.marker = v,
            "--pause-file" => c.pause_file = v,
            "--workers" => c.workers = v.parse().unwrap_or_else(|_| usage()),
            _ => usage(),
        }
        i += 2;
    }
    if c.index.is_empty() || c.upstreams.is_empty() { usage() }
    if let Err(e) = serve::run(c) {
        eprintln!("abl-engine serve: {}", e);
        std::process::exit(1);
    }
}

// abl-engine check --index F [--list] <domain>: blocked | allowed (listed exception) | unlisted
fn cmd_check(a: &[String]) {
    let (mut idx, mut name, mut list) = (String::new(), String::new(), false);
    let mut i = 2;
    while i < a.len() {
        if a[i] == "--index" { idx = a.get(i + 1).cloned().unwrap_or_default(); i += 2 } else if a[i] == "--list" { list = true; i += 1 } else { name = a[i].to_ascii_lowercase(); i += 1 }
    }
    match serve::load_index(&idx) {
        Ok(i) => {
            let (v, pos) = i.lookup(name.trim_end_matches('.').as_bytes());
            let w = match v { serve::Verdict::Block => "blocked", serve::Verdict::Allow => "allowed", serve::Verdict::Unlisted => "unlisted" };
            // with --list: the list that blocked the name, when the companion file says (`blocked <list>`)
            match (list, i.list_name(i.list_of(pos))) {
                (true, Some(n)) => println!("{} {}", w, &*n),
                _ => println!("{}", w),
            }
        }
        Err(e) => { eprintln!("index error: {}", e); std::process::exit(3) }
    }
}
