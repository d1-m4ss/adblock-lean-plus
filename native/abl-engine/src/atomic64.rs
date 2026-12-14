//! 64-bit counters on every target. 32-bit MIPS (mipsel_24kc, MT7621) and other targets without 64-bit atomics get a
//! small lock in place of `std::sync::atomic::AtomicU64`, with the same calls (`new`, `load`, `store`, `fetch_add`).
//! The counters are only touched once per query, so the lock costs nothing that shows.

#[cfg(target_has_atomic = "64")]
pub use std::sync::atomic::AtomicU64;

#[cfg(not(target_has_atomic = "64"))]
pub use self::locked::AtomicU64;

#[cfg(any(test, not(target_has_atomic = "64")))]
#[allow(dead_code)]
pub mod locked {
    use std::sync::atomic::Ordering;
    use std::sync::Mutex;

    #[derive(Debug, Default)]
    pub struct AtomicU64(Mutex<u64>);

    impl AtomicU64 {
        pub const fn new(v: u64) -> Self {
            AtomicU64(Mutex::new(v))
        }
        fn lock(&self) -> std::sync::MutexGuard<'_, u64> {
            // panic=abort: a poisoned lock can only be seen in tests; the value in it is still a valid u64
            self.0.lock().unwrap_or_else(|e| e.into_inner())
        }
        pub fn load(&self, _: Ordering) -> u64 {
            *self.lock()
        }
        pub fn store(&self, v: u64, _: Ordering) {
            *self.lock() = v;
        }
        /// wraps on overflow, like the atomic
        pub fn fetch_add(&self, v: u64, _: Ordering) -> u64 {
            let mut g = self.lock();
            let old = *g;
            *g = old.wrapping_add(v);
            old
        }
    }
}

#[cfg(test)]
mod tests {
    use super::locked::AtomicU64 as Locked;
    use std::sync::atomic::Ordering::Relaxed;
    use std::sync::Arc;

    #[test]
    fn locked_counter_behaves_like_the_atomic() {
        let c = Locked::new(5);
        assert_eq!(c.fetch_add(3, Relaxed), 5);
        assert_eq!(c.load(Relaxed), 8);
        c.store(u64::MAX, Relaxed);
        assert_eq!(c.fetch_add(2, Relaxed), u64::MAX);
        assert_eq!(c.load(Relaxed), 1);
        assert_eq!(Locked::default().load(Relaxed), 0);
    }

    #[test]
    fn locked_counter_loses_no_adds_across_threads() {
        let c = Arc::new(Locked::new(0));
        let hs: Vec<_> = (0..4)
            .map(|_| {
                let c = c.clone();
                std::thread::spawn(move || (0..10_000).for_each(|_| { c.fetch_add(1, Relaxed); }))
            })
            .collect();
        hs.into_iter().for_each(|h| h.join().unwrap());
        assert_eq!(c.load(Relaxed), 40_000);
    }
}
