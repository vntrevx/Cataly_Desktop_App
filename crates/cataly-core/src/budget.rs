//! Launch admission budget: protected control bytes, per-job floors reserved up front, bounded extra.

use std::sync::{Arc, Mutex};

struct State {
    live: usize,
    extra: u64,
}

struct Inner {
    max_jobs: usize,
    floor: u64,
    per_job: u64,
    pool: u64,
    state: Mutex<State>,
}

/// Shared admission budget. Floors for all `max_jobs` slots are reserved at construction,
/// so extra growth by one job can never consume the floor of a job not yet launched.
#[derive(Clone)]
pub struct Budget {
    inner: Arc<Inner>,
}

/// Live job slot. Not `Clone`; dropping it returns its floor and extra charge.
pub struct Lease {
    budget: Budget,
    extra: u64,
}

/// Bytes drawn from the shared extra pool with no job slot, floor or per-job cap.
/// Dropping it returns the full current charge.
pub struct Charge {
    budget: Budget,
    bytes: u64,
}

impl Inner {
    /// Moves one holder's extra from `old` to `new` if the pool allows it.
    /// A poisoned lock refuses all changes.
    fn swap(&self, old: u64, new: u64) -> bool {
        let Ok(mut s) = self.state.lock() else {
            return false;
        };
        let Some(others) = s.extra.checked_sub(old) else {
            return false;
        };
        match others.checked_add(new) {
            Some(total) if total <= self.pool => {
                s.extra = total;
                true
            }
            _ => false,
        }
    }

    fn release(&self, bytes: u64) {
        // Releasing only shrinks counters; admission still refuses on poison.
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        s.extra = s.extra.saturating_sub(bytes);
    }
}

impl Budget {
    pub fn new(
        max_jobs: usize,
        limit: u64,
        control: u64,
        floor: u64,
        per_job: u64,
    ) -> Option<Self> {
        if max_jobs == 0 || floor > per_job {
            return None;
        }
        let floors = u64::try_from(max_jobs).ok()?.checked_mul(floor)?;
        let pool = limit.checked_sub(floors.checked_add(control)?)?;
        let state = Mutex::new(State { live: 0, extra: 0 });
        Some(Self {
            inner: Arc::new(Inner {
                max_jobs,
                floor,
                per_job,
                pool,
                state,
            }),
        })
    }

    /// Admits a job if a slot is free. A poisoned lock denies admission.
    pub fn enter(&self) -> Option<Lease> {
        let mut s = self.inner.state.lock().ok()?;
        if s.live >= self.inner.max_jobs {
            return None;
        }
        s.live += 1;
        drop(s);
        Some(Lease {
            budget: self.clone(),
            extra: 0,
        })
    }

    /// Charges `bytes` against the shared extra pool, never a job floor or control.
    pub fn reserve(&self, bytes: u64) -> Option<Charge> {
        self.inner.swap(0, bytes).then(|| Charge {
            budget: self.clone(),
            bytes,
        })
    }

    /// Live floors plus extra; excludes protected control.
    pub fn used(&self) -> u64 {
        let s = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let live = u64::try_from(s.live).unwrap_or(u64::MAX);
        live.saturating_mul(self.inner.floor)
            .saturating_add(s.extra)
    }
}

impl Lease {
    /// Sets the exact reservation to `max(bytes, floor)`, capped by `per_job`.
    /// On failure the reservation is unchanged. A poisoned lock refuses all changes.
    pub fn resize(&mut self, bytes: u64) -> bool {
        let inner = &self.budget.inner;
        let target = bytes.max(inner.floor);
        if target > inner.per_job {
            return false;
        }
        let want = target - inner.floor;
        if !inner.swap(self.extra, want) {
            return false;
        }
        self.extra = want;
        true
    }

    pub fn bytes(&self) -> u64 {
        self.budget.inner.floor + self.extra
    }

    /// A separate pool charge. It may outlive this lease and never counts toward its cap.
    pub fn reserve_extra(&self, bytes: u64) -> Option<Charge> {
        self.budget.reserve(bytes)
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        // Releasing only shrinks counters; admission still refuses on poison.
        let mut s = self
            .budget
            .inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        s.live = s.live.saturating_sub(1);
        s.extra = s.extra.saturating_sub(self.extra);
    }
}

impl Charge {
    /// Sets the exact charge. On failure it is unchanged.
    pub fn resize(&mut self, bytes: u64) -> bool {
        if !self.budget.inner.swap(self.bytes, bytes) {
            return false;
        }
        self.bytes = bytes;
        true
    }

    pub fn bytes(&self) -> u64 {
        self.bytes
    }
}

impl Drop for Charge {
    fn drop(&mut self) {
        self.budget.inner.release(self.bytes);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unfair_hog_is_bounded() {
        let b = Budget::new(2, 100, 20, 10, 50).unwrap();
        let mut a = b.enter().unwrap();
        assert!(a.resize(50));
        assert!(!a.resize(51));
        let mut c = b.enter().unwrap();
        assert!(!c.resize(50));
        assert_eq!(c.bytes(), 10);
        assert!(c.resize(30));
        assert_eq!(b.used(), 80);
        assert!(a.resize(5));
        assert_eq!(a.bytes(), 10);
        assert_eq!(b.used(), 40);
    }

    #[test]
    fn concurrency_and_return() {
        let b = Budget::new(4, 1000, 100, 10, 200).unwrap();
        let held: Vec<_> = (0..4).map(|_| b.enter().unwrap()).collect();
        assert!(b.enter().is_none());
        drop(held);
        let hs: Vec<_> = (0..8)
            .map(|_| {
                let b = b.clone();
                std::thread::spawn(move || {
                    for _ in 0..200 {
                        if let Some(mut l) = b.enter() {
                            assert!(l.resize(150));
                            assert_eq!(l.bytes(), 150);
                            assert!(b.used() <= 900);
                        }
                    }
                })
            })
            .collect();
        for h in hs {
            h.join().unwrap();
        }
        assert_eq!(b.used(), 0);
    }

    #[test]
    fn charges_share_only_the_extra_pool() {
        // Pool is 100 - 20 control - 2 * 10 floors = 60.
        let b = Budget::new(2, 100, 20, 10, 50).unwrap();
        let mut c = b.reserve(40).unwrap();
        assert!(b.reserve(21).is_none());
        let lease = b.enter().unwrap();
        let mut extra = lease.reserve_extra(20).unwrap();
        assert_eq!(b.used(), 70);
        assert!(!c.resize(41));
        assert_eq!(c.bytes(), 40);
        assert!(c.resize(10));
        assert!(extra.resize(50));
        assert!(b.reserve(1).is_none());
        // Floors stay admissible while the pool is exhausted.
        let other = b.enter().unwrap();
        assert_eq!(b.used(), 80);
        drop((lease, other));
        assert_eq!(b.used(), 60);
        drop(extra);
        assert_eq!(b.used(), 10);
        drop(c);
        assert_eq!(b.used(), 0);
        assert!(b.reserve(60).is_some());
        assert!(b.reserve(u64::MAX).is_none());
        assert_eq!(b.used(), 0);
    }

    #[test]
    fn invalid_and_overflow() {
        assert!(Budget::new(0, 100, 0, 1, 1).is_none());
        assert!(Budget::new(1, 100, 0, 20, 10).is_none());
        assert!(Budget::new(usize::MAX, u64::MAX, 0, u64::MAX, u64::MAX).is_none());
        assert!(Budget::new(1, u64::MAX, u64::MAX, 1, 1).is_none());
        assert!(Budget::new(2, 100, 90, 10, 50).is_none());
        let b = Budget::new(1, 100, 0, 10, u64::MAX).unwrap();
        let mut l = b.enter().unwrap();
        assert!(!l.resize(u64::MAX));
        assert!(l.resize(100));
        assert_eq!(b.used(), 100);
    }
}
