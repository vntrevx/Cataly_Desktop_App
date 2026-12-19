use cataly_protocol::SpawnedHost;
use std::io;
use std::process::{Child, ExitStatus};
use std::time::{Duration, Instant};

pub(super) fn disconnect(host: SpawnedHost) -> Child {
    let SpawnedHost {
        child,
        connection,
        hints,
        standby,
    } = host;
    drop((connection, hints, standby));
    child
}

// Observe cleanup without a reaper thread or a signal on timeout.
pub(super) fn wait_for_exit(
    child: &mut Child,
    deadline: Instant,
) -> io::Result<Option<ExitStatus>> {
    wait_until(deadline, || child.try_wait().transpose()).transpose()
}

pub(super) fn wait_until<T>(
    deadline: Instant,
    mut observe: impl FnMut() -> Option<T>,
) -> Option<T> {
    loop {
        if let Some(value) = observe() {
            return Some(value);
        }
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return None;
        }
        std::thread::sleep(left.min(Duration::from_millis(20)));
    }
}
