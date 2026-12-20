//! Probe only an active subscriber between IPC frames. The ordinary hint
//! asks for a refresh; a silent model need not produce an event of its own.
use super::{Changes, pressure::Observer};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use std::io;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

const QUIET: Duration = Duration::from_secs(5);
const RESPONSE: Duration = Duration::from_secs(10);

pub(super) fn connected(
    channel: &UnixStream,
    changes: &Changes,
    observer: &Observer,
) -> io::Result<bool> {
    between_frames(
        changes,
        || observer.live(),
        |delay| readable(channel, delay),
    )
}

fn between_frames(
    changes: &Changes,
    live: impl Fn() -> bool,
    mut wait: impl FnMut(Duration) -> io::Result<bool>,
) -> io::Result<bool> {
    if !changes.subscribed() || !live() || wait(QUIET)? || !live() {
        return Ok(true);
    }
    // Coalesce with an outstanding edge. If the hint could not be delivered,
    // lack of a refresh isn't evidence of a hung client.
    changes.changed();
    Ok(!changes.subscribed() || wait(RESPONSE)? || !live())
}

fn readable(channel: &UnixStream, delay: Duration) -> io::Result<bool> {
    let deadline = Instant::now() + delay;
    let mut fds = [PollFd::new(channel, PollFlags::IN)];
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let timeout = Timespec::try_from(left).map_err(|_| io::ErrorKind::InvalidInput)?;
        match poll(&mut fds, Some(&timeout)) {
            // EOF and socket faults belong to the normal frame reader too.
            Ok(n) => return Ok(n != 0),
            Err(rustix::io::Errno::INTR) if !left.is_zero() => continue,
            Err(e) => return Err(e.into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::io::Write;

    #[test]
    fn silent_model_prompts_one_refresh_and_only_live_unanswered_work_expires() {
        let (client, host) = UnixStream::pair().unwrap();
        let (mut reader, writer) = UnixStream::pair().unwrap();
        reader.set_nonblocking(true).unwrap();
        let changes = Changes::new(Some(writer));
        let idle = |_| panic!("idle or unsubscribed connection was timed");
        assert!(between_frames(&changes, || true, idle).unwrap());
        changes.arm().unwrap();
        assert!(between_frames(&changes, || false, idle).unwrap());
        let live = Cell::new(true);
        for (answer, finish) in [(false, true), (false, false), (true, false)] {
            live.set(true);
            changes.arm().unwrap();
            let keep = between_frames(
                &changes,
                || live.get(),
                |delay| {
                    if delay == QUIET {
                        return Ok(false);
                    }
                    cataly_protocol::read_session_change(&mut reader)?;
                    if answer {
                        // Even one byte must go through the ordinary bounded reader.
                        (&client).write_all(&[0])?;
                    }
                    live.set(!finish);
                    readable(&host, Duration::ZERO)
                },
            )
            .unwrap();
            assert_eq!(keep, answer || finish);
        }
    }

    #[test]
    fn a_refresh_requires_a_new_arm_after_an_answer_or_last_window_close() {
        let (mut reader, writer) = UnixStream::pair().unwrap();
        reader.set_nonblocking(true).unwrap();
        let changes = Changes::new(Some(writer));
        for _ in 0..3 {
            changes.arm().unwrap();
            changes.received();
            let mut waits = [false, true].into_iter();
            assert!(between_frames(&changes, || true, |_| Ok(waits.next().unwrap())).unwrap());
            cataly_protocol::read_session_change(&mut reader).unwrap();
            changes.received();
            assert!(between_frames(&changes, || true, |_| panic!("no fresh hint")).unwrap());
        }
        changes.arm().unwrap();
        changes.unsubscribe();
        assert!(between_frames(&changes, || true, |_| panic!("no view")).unwrap());
        changes.arm().unwrap();
        assert!(!between_frames(&changes, || true, |_| Ok(false)).unwrap());
    }

    #[test]
    fn a_pending_hint_is_not_duplicated_and_failed_delivery_is_not_a_timeout() {
        use std::io::Read;
        let (mut reader, writer) = UnixStream::pair().unwrap();
        reader.set_nonblocking(true).unwrap();
        #[cfg(target_os = "macos")]
        rustix::net::sockopt::set_socket_nosigpipe(&writer, true).unwrap();
        let changes = Changes::new(Some(writer.try_clone().unwrap()));
        changes.arm().unwrap();
        changes.changed();
        assert!(!between_frames(&changes, || true, |_| Ok(false)).unwrap());
        assert_eq!(reader.read(&mut [0; 2]).unwrap(), 1);
        // Darwin can accept a send after the peer shuts down its read half.
        // Disable writes on the shared endpoint so the next send must fail.
        writer.shutdown(std::net::Shutdown::Write).unwrap();
        changes.arm().unwrap();
        assert!(between_frames(&changes, || true, |_| Ok(false)).unwrap());
        assert!(!changes.subscribed());
    }
}
