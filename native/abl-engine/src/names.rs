//! Device names for the statistics. IPv4: by address, from the DHCP leases and dnsmasq's hosts files. IPv6: a device has
//! several addresses that change, and only the router's neighbour table says which MAC each one belongs to.

use std::collections::{HashMap, HashSet};
use std::net::IpAddr;

/// IPv6 names remembered after the neighbour table forgot the address
const KEEP: usize = 4096;

fn norm(a: &str) -> Option<String> {
    a.parse::<IpAddr>().ok().map(|a| a.to_string())
}

/// a MAC with two different names has none ("")
fn add(m: &mut HashMap<String, String>, mac: &str, name: &str) {
    let e = m.entry(mac.to_string()).or_insert_with(|| name.to_string());
    if e != name {
        e.clear();
    }
}

/// What earlier samples of the neighbour table showed.
#[derive(Default)]
pub struct Memory {
    v6: HashMap<String, String>, // IPv6 address -> MAC, kept after the table forgot it
    proxy: HashSet<String>,      // MACs that answered for other devices (a repeater)
}

/// address -> name, from the leases file, the hosts files ("address name...") and `ip neigh show`
pub fn names(leases: &str, hosts: &str, neigh: &str, mem: &mut Memory) -> HashMap<String, String> {
    let mut by_addr: HashMap<String, String> = HashMap::new();
    let mut by_mac: HashMap<String, String> = HashMap::new(); // from the leases
    let mut leased: HashMap<String, String> = HashMap::new(); // address -> the MAC that holds its lease
    for l in hosts.lines() {
        let mut f = l.split_whitespace();
        if let Some(a) = f.next().and_then(norm) {
            // "address name.lan name": the short one, as in the leases
            let all: Vec<&str> = f.collect();
            if let Some(n) = all.iter().find(|n| !n.contains('.')).or_else(|| all.first()) {
                by_addr.insert(a, n.to_string());
            }
        }
    }
    for l in leases.lines() {
        let f: Vec<&str> = l.split(' ').collect();
        if f.len() >= 4 {
            let (mac, a) = (f[1].to_ascii_lowercase(), norm(f[2]));
            if f[3] != "*" {
                add(&mut by_mac, &mac, f[3]);
                if let Some(a) = &a {
                    by_addr.insert(a.clone(), f[3].to_string());
                }
            }
            if let Some(a) = a {
                leased.insert(a, mac);
            }
        }
    }
    if mem.v6.len() > KEEP {
        mem.v6.clear();
    }
    let mut by_static: HashMap<String, String> = HashMap::new(); // devices named by an address (a static entry)
    // "<address> dev <interface> lladdr <mac> [router] <state>"
    for l in neigh.lines() {
        let f: Vec<&str> = l.split_whitespace().collect();
        let Some(m) = f.iter().position(|w| *w == "lladdr").and_then(|i| f.get(i + 1)) else { continue };
        let (Some(a), m) = (norm(f[0]), m.to_ascii_lowercase()) else { continue };
        // behind a repeater the addresses show its MAC, the leases the devices' own
        if !a.contains(':') && leased.get(&a).map_or(false, |l| *l != m) {
            mem.proxy.insert(m);
            continue;
        }
        if let Some(n) = by_addr.get(&a) {
            add(&mut by_static, &m, n);
        }
        if a.contains(':') {
            mem.v6.insert(a, m);
        }
    }
    // IPv6 only: several IPv4 addresses behind one MAC (containers) stay apart
    for (a, m) in &mem.v6 {
        if mem.proxy.contains(m) || by_addr.contains_key(a) {
            continue;
        }
        if let Some(n) = by_mac.get(m).or_else(|| by_static.get(m)).filter(|n| !n.is_empty()) {
            by_addr.insert(a.clone(), n.clone());
        }
    }
    by_addr
}

/// the names as the router knows them now
pub fn current(leases: &str, mem: &mut Memory) -> HashMap<String, String> {
    let read = |p: &std::path::Path| std::fs::read_to_string(p).unwrap_or_default();
    let mut hosts = String::new();
    if let Ok(d) = std::fs::read_dir("/tmp/hosts") {
        for f in d.flatten() {
            hosts += &read(&f.path());
            hosts.push('\n');
        }
    }
    let neigh = std::process::Command::new("ip").args(["neigh", "show"]).output();
    let neigh = neigh.map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default();
    names(&read(std::path::Path::new(leases)), &hosts, &neigh, mem)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at<'a>(n: &'a HashMap<String, String>, a: &str) -> Option<&'a str> {
        n.get(a).map(String::as_str)
    }

    #[test]
    fn ipv6_addresses_get_the_name_of_their_mac() {
        let leases = "0 AA:bb:cc:00:00:01 10.0.0.9 Mac4Air 01:aa\n0 aa:bb:cc:00:00:02 10.0.0.4 BlackBox *\n0 aa:bb:cc:00:00:03 10.0.0.5 * *\n";
        let hosts = "fd66::9\tMac4Air.lan\tMac4Air\n10.0.0.7\tprinter\n";
        let neigh = "fd66:0:0:0:466:b7cb:292a:94f3 dev br-lan lladdr aa:bb:cc:00:00:01 REACHABLE\n\
                     fe80::1 dev br-lan lladdr aa:bb:cc:00:00:07 router STALE\n\
                     10.0.0.7 dev br-lan lladdr aa:bb:cc:00:00:07 STALE\n\
                     10.0.0.61 dev br-lan lladdr aa:bb:cc:00:00:02 STALE\n\
                     fe80::4 dev br-lan lladdr aa:bb:cc:00:00:02 STALE\n\
                     fe80::2 dev br-lan lladdr aa:bb:cc:00:00:03 STALE\n\
                     fe80::3 dev br-lan  FAILED\n";
        let n = names(leases, hosts, neigh, &mut Memory::default());
        assert_eq!(at(&n, "fd66::466:b7cb:292a:94f3"), Some("Mac4Air"), "a temporary address, by MAC");
        assert_eq!(at(&n, "fd66::9"), Some("Mac4Air"), "a DHCPv6 address, the short name of the hosts file");
        assert_eq!(at(&n, "fe80::1"), Some("printer"), "named by its IPv4 address only");
        assert_eq!(at(&n, "fe80::4"), Some("BlackBox"));
        assert_eq!(at(&n, "10.0.0.61"), None, "another IPv4 address behind a known MAC stays apart");
        assert_eq!(at(&n, "fe80::2"), None, "no name known");
    }

    #[test]
    fn a_mac_shared_by_several_devices_names_none() {
        // behind a repeater: the phone's lease has its own MAC, the neighbour table shows the repeater's
        let leases = "0 aa:00:00:00:00:01 10.0.0.2 repeater *\n0 aa:00:00:00:00:02 10.0.0.3 phone *\n";
        let mut mem = Memory::default();
        let n = names(leases, "", "fe80::5 dev br-lan lladdr aa:00:00:00:00:01 STALE\n", &mut mem);
        assert_eq!(at(&n, "fe80::5"), Some("repeater"));
        // the table forgot that address before the repeater showed itself: the name goes all the same
        let n = names(leases, "", "10.0.0.3 dev br-lan lladdr aa:00:00:00:00:01 STALE\n", &mut mem);
        assert_eq!(at(&n, "fe80::5"), None);
        assert_eq!(at(&names(leases, "", "", &mut mem), "fe80::5"), None, "and it stays a repeater");
        // two static names on one MAC without a lease
        let hosts = "10.0.0.8 one\n10.0.0.9 two\n";
        let neigh = "10.0.0.8 dev x lladdr aa:00:00:00:00:08 STALE\n10.0.0.9 dev x lladdr aa:00:00:00:00:08 STALE\nfe80::8 dev x lladdr aa:00:00:00:00:08 STALE\n";
        assert_eq!(at(&names("", hosts, neigh, &mut mem), "fe80::8"), None);
        // an address the table forgot keeps its name
        names(leases, "", "fe80::6 dev br-lan lladdr aa:00:00:00:00:02 STALE\n", &mut mem);
        assert_eq!(at(&names(leases, "", "", &mut mem), "fe80::6"), Some("phone"));
    }
}
