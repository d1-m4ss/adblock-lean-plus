#![no_main]
// the index file reader on arbitrary bytes (header, size, checksum, ordering): never panics, accepts only well-formed files
#[path = "../../abl-engine/src/index.rs"]
#[allow(dead_code)]
mod index;
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let path = format!("/tmp/abl-fuzz-index-{}", std::process::id());
    if std::fs::write(&path, data).is_ok() {
        if let Ok((_, keys)) = index::read(&path) {
            assert!(keys.windows(2).all(|w| w[0] < w[1]));
        }
        let _ = index::verify(&path);
    }
});
