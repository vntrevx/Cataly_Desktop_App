//! Edge-triggered change hints over a dedicated, pre-validated socketpair.

use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicU8, Ordering};

use cataly_protocol::{Fault, SESSION_CHANGE};
use rustix::io::Errno;
use rustix::net::{SendFlags, send};

/// Socket usable. Cleared permanently on any send failure; never set again.
const LIVE: u8 = 1;
/// When LIVE, one hint is owed and consumed by exactly one `changed`.
const ARMED: u8 = 2;
// An accepted arm stays observable until the first request after delivery.
const SUBSCRIBED: u8 = 4;
// A vanished peer must never raise SIGPIPE. Darwin has no MSG_NOSIGNAL;
// The host sets SO_NOSIGPIPE before advertising the socket instead.
#[cfg(target_os = "linux")]
const FLAGS: SendFlags = SendFlags::DONTWAIT.union(SendFlags::NOSIGNAL);
#[cfg(target_os = "macos")]
const FLAGS: SendFlags = SendFlags::DONTWAIT;

#[derive(Default)]
pub(in crate::probe) struct Changes {
    socket: Option<UnixStream>,
    state: AtomicU8,
}

impl Changes {
    pub(in crate::probe) fn new(socket: Option<UnixStream>) -> Self {
        let state = AtomicU8::new(if socket.is_some() { LIVE } else { 0 });
        Self { socket, state }
    }

    /// Control thread only, before reading state.
    pub(in crate::probe) fn arm(&self) -> Result<(), Fault> {
        if self.socket.is_none() {
            return Err(Fault::Unsupported);
        }
        // AcqRel RMW pairs with the RMW in `changed`. Either that call observes ARMED,
        // or its preceding state writes happen-before our subsequent state reads.
        if self.state.fetch_or(ARMED | SUBSCRIBED, Ordering::AcqRel) & LIVE == 0 {
            return Err(Fault::Unavailable);
        }
        Ok(())
    }

    #[cfg(any(target_os = "linux", feature = "macos-local"))]
    pub(in crate::probe) fn subscribed(&self) -> bool {
        self.state.load(Ordering::Acquire) & (LIVE | SUBSCRIBED) == (LIVE | SUBSCRIBED)
    }

    /// Only the controller arms a subscription. A non-watch request answers
    /// the last delivered edge, but cannot consume an arm still awaiting one.
    #[cfg(any(target_os = "linux", feature = "macos-local"))]
    pub(in crate::probe) fn received(&self) {
        if self.state.load(Ordering::Acquire) == (LIVE | SUBSCRIBED) {
            self.state.fetch_and(!SUBSCRIBED, Ordering::AcqRel);
        }
    }

    #[cfg(any(target_os = "linux", feature = "macos-local"))]
    pub(in crate::probe) fn unsubscribe(&self) {
        self.state.fetch_and(LIVE, Ordering::AcqRel);
    }

    /// Call after a state transition, from any task. Never blocks, never panics.
    pub(in crate::probe) fn changed(&self) {
        let Some(socket) = &self.socket else { return };
        // Always a write, never a bare load, so the release reaches the next `arm`.
        let before = self.state.fetch_and(!ARMED, Ordering::AcqRel);
        if before & (LIVE | ARMED) != (LIVE | ARMED) {
            return;
        }
        let sent = loop {
            match send(socket, &[SESSION_CHANGE], FLAGS) {
                Err(e) if e == Errno::INTR => {}
                other => break other,
            }
        };
        if !matches!(sent, Ok(1)) {
            self.state.store(0, Ordering::Release);
            let _ = socket.shutdown(Shutdown::Write);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{ErrorKind, Read};

    fn pair() -> (UnixStream, UnixStream) {
        let pair = UnixStream::pair().unwrap();
        #[cfg(target_os = "macos")]
        {
            // Match ipc::independent_hint. MSG_DONTWAIT alone can still
            // block a Darwin AF_UNIX sender when the peer stops draining.
            pair.0.set_nonblocking(true).unwrap();
            rustix::net::sockopt::set_socket_nosigpipe(&pair.0, true).unwrap();
        }
        pair
    }

    fn pending(peer: &mut UnixStream) -> usize {
        let mut buf = [0u8; 8];
        match peer.read(&mut buf) {
            Ok(n) => {
                assert!(buf[..n].iter().all(|&b| b == 1));
                n
            }
            Err(e) => {
                assert_eq!(e.kind(), ErrorKind::WouldBlock);
                0
            }
        }
    }

    #[test]
    fn collapses_rearms_and_disables() {
        assert!(matches!(Changes::new(None).arm(), Err(Fault::Unsupported)));
        assert!(matches!(Changes::default().arm(), Err(Fault::Unsupported)));
        let (a, mut b) = pair();
        b.set_nonblocking(true).unwrap();
        let changes = Changes::new(Some(a));
        for _ in 0..2 {
            assert!(changes.arm().is_ok());
            std::thread::scope(|s| {
                for _ in 0..8 {
                    s.spawn(|| changes.changed());
                }
            });
            assert_eq!(pending(&mut b), 1);
        }
        changes.changed();
        assert_eq!(pending(&mut b), 0);
        // Other concurrent subprocess tests may briefly inherit the peer
        // between fork and exec. Shut down the endpoint, not just this fd.
        b.shutdown(Shutdown::Read).unwrap();
        drop(b);
        assert!(changes.arm().is_ok());
        changes.changed();
        assert!(matches!(changes.arm(), Err(Fault::Unavailable)));
        changes.changed();
    }

    #[test]
    fn full_socket_disables_hints_without_waiting() {
        let (sender, _reader) = pair();
        loop {
            match send(&sender, &[SESSION_CHANGE], FLAGS) {
                Ok(1) => continue,
                Err(Errno::AGAIN) => break,
                other => panic!("unexpected send: {other:?}"),
            }
        }
        let changes = Changes::new(Some(sender));
        changes.arm().unwrap();
        changes.changed();
        assert_eq!(changes.arm(), Err(Fault::Unavailable));
    }
}
