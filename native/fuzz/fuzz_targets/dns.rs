#![no_main]
// parse_query, upstream_query, nxdomain, servfail, null_answer, formerr, truncated, response_info, same_question on arbitrary bytes
#[path = "../../abl-engine/src/dns.rs"]
#[allow(dead_code)]
mod dns;
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let _ = dns::formerr(data);
    if let Some(q) = dns::parse_query(data) {
        let u = dns::upstream_query(data, &q);
        // what we send upstream must parse again, and carry the same question
        let q2 = dns::parse_query(&u).expect("upstream query parses");
        assert_eq!(q.qname, q2.qname);
        assert_eq!((q.qtype, q.qclass), (q2.qtype, q2.qclass));
        let n = dns::nxdomain(data, &q);
        assert!(dns::response_info(&n).is_some());
        let _ = dns::servfail(data, &q);
        let _ = dns::null_answer(data, &q);
        let _ = dns::truncated(&n, q.qend.min(n.len()));
        let _ = dns::same_question(data, &u, q.qend);
    }
    if let Some(r) = dns::response_info(data) {
        for o in r.offs {
            assert!(o + 4 <= data.len());
        }
    }
});
