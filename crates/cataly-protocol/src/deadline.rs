//! Absolute-deadline I/O over a blocking, exclusively used `UnixStream`.
use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

/// Applies one absolute deadline to every read/write. Each call sets the remaining
/// time before I/O, never retries or re-sends, and yields `TimedOut` once the deadline passes.
/// The socket must be in blocking mode and not used concurrently elsewhere.
pub struct Deadline<'a> {
    socket: &'a UnixStream,
    expires: Option<Instant>,
    idle: Option<Duration>,
    written: u64,
}

impl<'a> Deadline<'a> {
    pub fn new(socket: &'a UnixStream, expires: Instant) -> Self {
        Self {
            socket,
            expires: Some(expires),
            idle: None,
            written: 0,
        }
    }

    /// Host file worker only: no deadline until a read first returns bytes, then `budget`.
    pub fn idle(socket: &'a UnixStream, budget: Duration) -> Self {
        Self {
            socket,
            expires: None,
            idle: Some(budget),
            written: 0,
        }
    }

    /// Bytes the socket accepted through this value, including a write whose
    /// result became `TimedOut` because the deadline passed during it. A
    /// failed socket write accepts no bytes.
    pub(crate) fn written(&self) -> u64 {
        self.written
    }

    fn remaining(&self) -> io::Result<Option<Duration>> {
        let Some(e) = self.expires else {
            return Ok(None);
        };
        match e.checked_duration_since(Instant::now()) {
            Some(d) if !d.is_zero() => Ok(Some(d)),
            _ => Err(timed_out()),
        }
    }

    fn accepted(&mut self, r: io::Result<usize>) -> io::Result<usize> {
        if let Ok(n) = r {
            self.written += n as u64;
        }
        self.finish(r)
    }

    fn finish<T>(&self, r: io::Result<T>) -> io::Result<T> {
        if self.expires.is_some_and(|e| Instant::now() >= e) {
            return Err(timed_out());
        }
        r.map_err(|e| {
            if e.kind() == io::ErrorKind::WouldBlock {
                timed_out()
            } else {
                e
            }
        })
    }
}

fn timed_out() -> io::Error {
    io::ErrorKind::TimedOut.into()
}

impl Read for Deadline<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let r = match self.socket.set_read_timeout(self.remaining()?) {
            Ok(()) => self.socket.read(buf),
            // Darwin can reject SO_RCVTIMEO after peer close even with
            // unread data. Only an actual recv can distinguish it from EOF.
            // Never risk blocking with the previous (possibly idle) timeout.
            #[cfg(target_os = "macos")]
            Err(error) if error.raw_os_error() == Some(rustix::io::Errno::INVAL.raw_os_error()) => {
                use rustix::net::{RecvFlags, recv};
                recv(self.socket, buf, RecvFlags::DONTWAIT)
                    .map(|(n, _)| n)
                    .map_err(Into::into)
            }
            Err(error) => return Err(error),
        };
        if let Ok(1..) = r
            && let Some(b) = self.idle.take()
        {
            self.expires = Some(Instant::now().checked_add(b).ok_or_else(timed_out)?);
        }
        self.finish(r)
    }
}

impl Write for Deadline<'_> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.socket.set_write_timeout(self.remaining()?)?;
        let r = self.socket.write(buf);
        self.accepted(r)
    }

    fn write_vectored(&mut self, parts: &[io::IoSlice<'_>]) -> io::Result<usize> {
        self.socket.set_write_timeout(self.remaining()?)?;
        let r = self.socket.write_vectored(parts);
        self.accepted(r)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use io::ErrorKind::{TimedOut, WouldBlock};

    #[test]
    fn peer_close_preserves_queued_bytes_then_reports_eof() {
        for idle in [true, false] {
            let (a, mut b) = UnixStream::pair().unwrap();
            b.write_all(b"abc").unwrap();
            drop(b);
            let budget = Duration::from_secs(2);
            let mut stream = if idle {
                Deadline::idle(&a, budget)
            } else {
                Deadline::new(&a, Instant::now() + budget)
            };
            let mut bytes = [0; 3];
            stream.read_exact(&mut bytes[..1]).unwrap();
            stream.read_exact(&mut bytes[1..]).unwrap();
            assert_eq!(&bytes, b"abc");
            assert_eq!(stream.read(&mut [0]).unwrap(), 0);
        }
    }

    #[test]
    fn expired_ready_read_consumes_nothing() {
        let (mut a, mut b) = UnixStream::pair().unwrap();
        b.write_all(b"x").unwrap();
        let err = Deadline::new(&a, Instant::now())
            .read(&mut [0; 1])
            .unwrap_err();
        assert_eq!(err.kind(), TimedOut);
        assert_eq!(a.read(&mut [0; 1]).unwrap(), 1);
    }

    #[test]
    fn expired_blocked_read_returns_immediately() {
        let (a, _b) = UnixStream::pair().unwrap();
        let err = Deadline::new(&a, Instant::now())
            .read(&mut [0; 1])
            .unwrap_err();
        assert_eq!(err.kind(), TimedOut);
    }

    #[test]
    fn expired_write_sends_nothing() {
        let (a, mut b) = UnixStream::pair().unwrap();
        assert_eq!(
            Deadline::new(&a, Instant::now())
                .write(b"x")
                .unwrap_err()
                .kind(),
            TimedOut
        );
        b.set_nonblocking(true).unwrap();
        assert_eq!(b.read(&mut [0; 1]).unwrap_err().kind(), WouldBlock);
    }

    #[test]
    fn accepted_bytes_count_even_when_expiry_reports_timed_out() {
        // Each tiny budget expires before the write (nothing sent) or during
        // it (sent, yet reported TimedOut). The count must match the peer.
        for micros in (0..512).map(|i| i % 16) {
            let (a, mut b) = UnixStream::pair().unwrap();
            let mut d = Deadline::new(&a, Instant::now() + Duration::from_micros(micros));
            let result = d.write(b"xyz");
            b.set_nonblocking(true).unwrap();
            let received = match b.read(&mut [0; 4]) {
                Ok(n) => n,
                Err(e) if e.kind() == WouldBlock => 0,
                Err(e) => panic!("{e}"),
            };
            assert_eq!(d.written(), received as u64);
            if let Ok(n) = result {
                assert_eq!(n, received);
            }
        }
    }

    #[test]
    fn idle_arms_on_first_bytes_and_checks_after_success() {
        let (a, mut b) = UnixStream::pair().unwrap();
        b.write_all(b"xyz").unwrap();
        assert_eq!(
            Deadline::idle(&a, Duration::from_secs(60))
                .read(&mut [0; 1])
                .unwrap(),
            1
        );
        let mut d = Deadline::idle(&a, Duration::ZERO);
        assert_eq!(d.read(&mut [0; 1]).unwrap_err().kind(), TimedOut);
        assert_eq!(d.read(&mut [0; 1]).unwrap_err().kind(), TimedOut);
    }
}
