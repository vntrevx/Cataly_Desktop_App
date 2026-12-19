//! A pressure notification is a request to shed work, not evidence that
//! the child stopped. Weak links cannot prolong any turn's reservation.
//! The scheduler owns the monitor: no watch runs before approved work or
//! after it is all joined. macOS has no pressure events: it samples only
//! while work is live.
#[cfg(target_os = "linux")]
use super::checks;
use super::{Job, Phase, memory};
use cataly_core::pressure;
use std::io;
use std::sync::{Arc, Mutex, Weak, mpsc};
use std::time::{Duration, Instant};

#[derive(Default)]
struct Active {
    jobs: Mutex<Vec<Weak<Job>>>,
    #[cfg(target_os = "linux")]
    check: Mutex<Weak<checks::Live>>,
}

impl Active {
    #[cfg(target_os = "linux")]
    fn check(&self) -> Option<Arc<checks::Live>> {
        self.check
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .upgrade()
    }

    fn live(&self) -> bool {
        // Finished work can still be held for a later read or copy.
        #[cfg(target_os = "linux")]
        if self.check().is_some_and(|task| task.active()) {
            return true;
        }
        let jobs = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        jobs.iter().any(|entry| {
            entry
                .upgrade()
                .is_some_and(|job| job.lock().turn.phase() != Phase::Finished)
        })
    }

    fn sample(
        &self,
        wake: mpsc::Receiver<()>,
        period: Duration,
        mut measure: impl FnMut() -> io::Result<u64>,
    ) {
        // A registration before the event watch failed also leaves a wake.
        // Coalesce new arrivals without postponing a stalled turn's deadline.
        while wake.recv().is_ok() {
            let mut last = Instant::now();
            while self.live() {
                let left = period.saturating_sub(last.elapsed());
                if !left.is_zero() {
                    match wake.recv_timeout(left) {
                        Err(mpsc::RecvTimeoutError::Disconnected) => return,
                        Ok(()) | Err(mpsc::RecvTimeoutError::Timeout) => continue,
                    }
                }
                if measure().is_ok_and(|room| room < pressure::HEADROOM) {
                    self.shed();
                }
                last = Instant::now();
            }
        }
    }

    fn shed(&self) {
        // Prefer stopping a disposable sandbox to losing a live answer.
        #[cfg(target_os = "linux")]
        if self.check().is_some_and(|task| task.stop()) {
            return;
        }
        let jobs = self.jobs.lock().unwrap_or_else(|e| e.into_inner());
        // Coalesced events cannot cascade across all jobs while a previous
        // pressure stop is waiting for its bounded cleanup.
        let mut candidate = None;
        for job in jobs.iter().rev().filter_map(Weak::upgrade) {
            let state = job.lock();
            match state.turn.phase() {
                Phase::Finished => continue,
                Phase::Stopping if state.pressured => return,
                Phase::Stopping => continue,
                _ => {}
            }
            drop(state);
            if candidate.is_none() {
                candidate = Some(job);
            }
        }
        drop(jobs);
        if let Some(job) = candidate {
            job.request_stop(true);
        }
    }
}

pub(super) struct Monitor {
    active: Arc<Active>,
    // Drop the sole sender before Watch waits for its worker to exit.
    wake: mpsc::SyncSender<()>,
    #[cfg(target_os = "linux")]
    watch: Option<memory::Watch>,
    #[cfg(target_os = "macos")]
    _sampler: Sampler,
}

// Joined after the wake sender drops, which ends the sampler's wait.
#[cfg(target_os = "macos")]
struct Sampler(Option<std::thread::JoinHandle<()>>);

#[cfg(target_os = "macos")]
impl Drop for Sampler {
    fn drop(&mut self) {
        if let Some(owner) = self.0.take() {
            let _ = owner.join();
        }
    }
}

impl Monitor {
    #[cfg(target_os = "macos")]
    pub fn start() -> Self {
        Self::sample(Duration::from_secs(1), memory::available)
    }

    // A failed spawn leaves admission-time checks only, as a failed Linux watch.
    #[cfg(target_os = "macos")]
    fn sample(period: Duration, measure: impl FnMut() -> io::Result<u64> + Send + 'static) -> Self {
        let active = Arc::new(Active::default());
        let (wake, receiver) = mpsc::sync_channel(1);
        let fallback = active.clone();
        let owner = std::thread::Builder::new()
            .name("memory".into())
            .spawn(move || fallback.sample(receiver, period, measure))
            .ok();
        Self {
            active,
            wake,
            _sampler: Sampler(owner),
        }
    }

    #[cfg(target_os = "linux")]
    pub fn start() -> Self {
        let active = Arc::new(Active::default());
        let (wake, receiver) = mpsc::sync_channel(1);
        let events = active.clone();
        let fallback = active.clone();
        let watch = memory::Watch::start(
            move || events.shed(),
            move || fallback.sample(receiver, Duration::from_secs(1), memory::available),
        )
        .ok();
        Self {
            active,
            wake,
            watch,
        }
    }

    #[cfg(all(test, target_os = "macos"))]
    pub(super) fn sampling(measure: impl FnMut() -> io::Result<u64> + Send + 'static) -> Self {
        Self::sample(Duration::from_millis(5), measure)
    }

    #[cfg(all(test, target_os = "linux"))]
    pub(super) fn sampling(measure: impl FnMut() -> io::Result<u64> + Send + 'static) -> Self {
        let active = Arc::new(Active::default());
        let (wake, receiver) = mpsc::sync_channel(1);
        let fallback = active.clone();
        let watch = Some(memory::Watch::without_events(move || {
            fallback.sample(receiver, Duration::from_millis(5), measure);
        }));
        Self {
            active,
            wake,
            watch,
        }
    }

    #[cfg(target_os = "linux")]
    pub fn register_check(&self, task: &Arc<checks::Live>) {
        *self.active.check.lock().unwrap_or_else(|e| e.into_inner()) = Arc::downgrade(task);
        let _ = self.wake.try_send(());
    }

    pub fn register(&self, job: &Arc<Job>) {
        let mut jobs = self.active.jobs.lock().unwrap_or_else(|e| e.into_inner());
        jobs.retain(|entry| entry.strong_count() != 0);
        jobs.push(Arc::downgrade(job));
        drop(jobs);
        let _ = self.wake.try_send(());
    }

    #[cfg(target_os = "linux")]
    pub fn watching(&self) -> bool {
        self.watch.as_ref().is_some_and(memory::Watch::active)
    }

    // Sampling is not an event watch.
    #[cfg(target_os = "macos")]
    pub fn watching(&self) -> bool {
        false
    }
}

#[cfg(test)]
mod tests {
    use super::super::{Budget, Notify, Policy, State};
    use super::*;

    fn jobs(budget: &Budget) -> impl Fn() -> Arc<Job> {
        #[cfg(target_os = "linux")]
        let policy = {
            let exe = std::env::current_exe().unwrap();
            Policy::capture(&exe, &exe, None).unwrap()
        };
        // macOS accepts only the system guard and a trusted engine.
        #[cfg(target_os = "macos")]
        let policy = Policy::capture(
            std::path::Path::new(crate::probe::darwin::SANDBOX_EXEC),
            std::path::Path::new("/usr/bin/true"),
            None,
        )
        .unwrap();
        let policy = Arc::new(policy);
        move || {
            Arc::new(Job {
                #[cfg(target_os = "linux")]
                delegated: false,
                #[cfg(target_os = "linux")]
                draft: 0,
                session: String::new(),
                root: String::new(),
                window: 0,
                #[cfg(target_os = "linux")]
                project_generation: 0,
                policy: policy.clone(),
                changes: Arc::default(),
                #[cfg(target_os = "linux")]
                terminal: Default::default(),
                cancel: Notify::new(),
                state: Mutex::new(State::new(budget.enter().unwrap())),
            })
        }
    }

    #[test]
    fn pressure_targets_one_live_turn_and_keeps_its_partial_output() {
        let budget = Budget::new(3, 4096, 1024, 1024, 1024).unwrap();
        let job = jobs(&budget);
        let first = job();
        let second = job();
        let done = job();
        first.begin().unwrap();
        second.begin().unwrap();
        second.append("partial").unwrap();
        done.begin().unwrap();
        done.lock().turn.finish(Some("keep".into()));
        let jobs = Active {
            jobs: Mutex::new(vec![
                Arc::downgrade(&first),
                Arc::downgrade(&second),
                Arc::downgrade(&done),
            ]),
            #[cfg(target_os = "linux")]
            check: Mutex::default(),
        };
        jobs.shed();
        let version = second.info().version;
        jobs.shed();
        assert_eq!(version, second.info().version);
        assert_eq!(first.lock().turn.phase(), Phase::Sending);
        assert!(second.stopped());
        assert_eq!(second.lock().turn.text(), "partial");
        assert!(done.info().success);
        assert_eq!(budget.used(), 3072);
        drop(second);
        assert_eq!(budget.used(), 2048);
        jobs.shed();
        assert!(first.stopped());
    }

    #[test]
    fn fallback_stops_a_stalled_answer_only_on_known_low_headroom() {
        let budget = Budget::new(2, 3072, 1024, 1024, 1024).unwrap();
        let job = jobs(&budget);
        let stalled = job();
        stalled.begin().unwrap();
        stalled.append("retained").unwrap();
        let finished = job();
        finished.begin().unwrap();
        finished.lock().turn.finish(Some("finished".into()));

        let (tx, rx) = mpsc::channel();
        let weak = Arc::downgrade(&stalled);
        let mut samples = [
            Err(io::ErrorKind::PermissionDenied.into()),
            Ok(pressure::HEADROOM),
            Ok(pressure::HEADROOM - 1),
        ]
        .into_iter();
        let monitor = Monitor::sampling(move || {
            if let Some(job) = weak.upgrade() {
                let _ = tx.send(job.stopped());
            }
            samples.next().unwrap_or(Ok(pressure::HEADROOM))
        });
        monitor.register(&finished);
        assert!(!monitor.active.live());
        monitor.register(&stalled);
        for expected in [false, false, false, true] {
            assert_eq!(rx.recv_timeout(Duration::from_secs(2)).unwrap(), expected);
        }
        assert!(stalled.lock().pressured);
        assert_eq!(stalled.lock().turn.text(), "retained");
        stalled.lock().turn.finish(None);
        assert!(!monitor.active.live());
        assert_eq!(finished.lock().turn.text(), "finished");
    }
}
