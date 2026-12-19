//! Darwin local-turn lease. A trusted holder, `own-local-home`, is the direct
//! parent of the single confined engine. It creates the private home. The
//! controller binds the relay listener and the `::1` pin on the same port and
//! keeps both until `finish` has settled the holder; the holder keeps its
//! copies until it has reaped the engine, even after the controller dies.
//!
//! Engine RPC flows through the holder's stdin and stdout, which it detaches
//! from itself after the spawn. Its stderr is the control socket:
//!
//! - holder: `<home>\n`; the controller writes the turn profile there;
//! - controller: `G` with the relay listener and the pin, in that order, as
//!   one `SCM_RIGHTS` message;
//! - holder: `S` started, or `M` missing engine before cleaning up;
//! - controller: closing its end aborts a running engine;
//! - holder: NUL as its last act, once the engine is reaped, both ports are
//!   released and the home is removed. A failure before the home exists
//!   sends NUL alone. Without it there is no cleanup evidence.
//!
//! No home path, status byte or panic message contains NUL, so a holder
//! that dies mid-write can never leave something that reads as cleanup.
use super::endpoint::Endpoint;
use crate::probe::{Failure, TEMP_ROOT, setup};
use rustix::{
    event::{PollFd, PollFlags, Timespec, poll},
    io::{FdFlags, fcntl_setfd, retry_on_intr},
    net::{
        self, RecvAncillaryBuffer, RecvAncillaryMessage, RecvFlags, ReturnFlags,
        SendAncillaryBuffer, SendAncillaryMessage, SendFlags, SocketType,
    },
    process::{Pid, WaitId, WaitIdOptions, waitid},
};
use std::{
    fs::File,
    io::{self, IoSlice, IoSliceMut, Write},
    mem::MaybeUninit,
    net::{Ipv4Addr, Ipv6Addr, SocketAddrV4, SocketAddrV6},
    os::fd::{AsFd, OwnedFd},
    path::{Path, PathBuf},
    process::{ExitStatus, Stdio},
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, Interest},
    net::{TcpListener, UnixStream},
    process::{Child, Command},
    time::timeout,
};

const GO: u8 = b'G';
const STARTED: u8 = b'S';
const MISSING: u8 = b'M';
const CLEANED: u8 = 0;

// Controller bounds. The holder itself never gives up on a reap.
const HANDSHAKE: Duration = Duration::from_secs(5);
const SETTLE: Duration = Duration::from_secs(5);
// A controller that gave up closes the socket sooner.
const WAIT_GO: Timespec = Timespec {
    tv_sec: 10,
    tv_nsec: 0,
};
// An unread home line, a status byte and the cleanup marker.
const MAX_PENDING: usize = 160;

/// One started engine under its holder. `child` is the holder: its stdio is
/// the engine's RPC and it exits successfully only after a successful engine
/// exit and a complete cleanup. Never signal it or its group; always end
/// with `finish`, which also proves cleanup after `wait_success`.
pub(super) struct Lease {
    pub(super) home: PathBuf,
    pub(super) listener: TcpListener,
    pub(super) child: Child,
    pub(super) base_url: String,
    pin: OwnedFd,
    control: Control,
}

impl Lease {
    pub(super) async fn finish(self) -> Result<(), Failure> {
        let Self {
            mut child,
            control,
            listener,
            pin,
            ..
        } = self;
        let result = settle(control, &mut child).await;
        // Hold both ports through the holder's settlement, even a failed one.
        drop((listener, pin));
        result
    }
}

fn valid(engine: &Path, session: &str, model: &str, destination: u16) -> bool {
    engine.is_absolute()
        && cataly_core::valid_session(session)
        && Endpoint::new(&destination.to_string(), model).is_ok()
}

pub(super) async fn launch(
    engine: &Path,
    session: &str,
    model: &str,
    destination: u16,
    nonce: &str,
) -> Result<Lease, Failure> {
    if !valid(engine, session, model, destination) || !cataly_core::valid_session(nonce) {
        return Err(Failure::Profile);
    }
    let host = crate::probe::darwin::host().map_err(|_| Failure::Isolation)?;
    let (listener, pin, mut control, mut child) = {
        // Darwin sets close-on-exec after creating each descriptor.
        let _guard = super::spawn_guard();
        let relay = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
            .map_err(|_| Failure::Isolation)?;
        let port = relay.local_addr().map_err(|_| Failure::Isolation)?.port();
        if port == destination {
            return Err(Failure::Isolation);
        }
        // Seatbelt's localhost grant covers ::1 as well as the relay address.
        let pin = crate::probe::darwin::pin_v6(port).map_err(|_| Failure::Isolation)?;
        relay
            .set_nonblocking(true)
            .map_err(|_| Failure::Isolation)?;
        let listener = TcpListener::from_std(relay).map_err(|_| Failure::Isolation)?;
        let (stream, peer) = std::os::unix::net::UnixStream::pair().map_err(|_| Failure::Io)?;
        net::sockopt::set_socket_nosigpipe(&stream, true).map_err(|_| Failure::Io)?;
        stream.set_nonblocking(true).map_err(|_| Failure::Io)?;
        let stream = UnixStream::from_std(stream).map_err(|_| Failure::Io)?;
        // Its own group keeps terminal signals from preempting cleanup.
        let child = Command::new(host)
            .arg("own-local-home")
            .arg(engine)
            .arg(session)
            .arg(model)
            .arg(destination.to_string())
            .env_clear()
            .current_dir("/")
            .process_group(0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::from(OwnedFd::from(peer)))
            .spawn()
            .map_err(|_| Failure::Spawn)?;
        (
            listener,
            pin,
            Control {
                stream,
                cleaned: false,
            },
            child,
        )
    };
    let started = timeout(
        HANDSHAKE,
        handshake(&mut control, &listener, &pin, model, nonce),
    )
    .await
    .unwrap_or(Err(Failure::Deadline));
    match started {
        Ok((home, base_url)) => Ok(Lease {
            home,
            listener,
            child,
            base_url,
            pin,
            control,
        }),
        Err(failure) => {
            let settled = settle(control, &mut child).await;
            drop((listener, pin));
            settled?;
            Err(failure)
        }
    }
}

async fn handshake(
    control: &mut Control,
    relay: &TcpListener,
    pin: &OwnedFd,
    model: &str,
    nonce: &str,
) -> Result<(PathBuf, String), Failure> {
    let home = control.home().await?;
    let port = relay.local_addr().map_err(|_| Failure::Isolation)?.port();
    let (profile, base_url) = setup::profile(port, nonce, model, false);
    crate::probe::write_profile(&home, setup::LOCAL_CONFIG, &profile)
        .map_err(|_| Failure::Profile)?;
    control.go(relay, pin).await?;
    match control.byte().await? {
        Some(STARTED) => Ok((home, base_url)),
        Some(MISSING) => Err(Failure::Missing),
        _ => Err(Failure::Isolation),
    }
}

struct Control {
    stream: UnixStream,
    // The cleanup marker was already consumed during the handshake.
    cleaned: bool,
}

impl Control {
    async fn byte(&mut self) -> Result<Option<u8>, Failure> {
        let mut byte = [0];
        let read = self.stream.read(&mut byte).await.map_err(|_| Failure::Io)?;
        let byte = (read == 1).then_some(byte[0]);
        self.cleaned |= byte == Some(CLEANED);
        Ok(byte)
    }

    async fn home(&mut self) -> Result<PathBuf, Failure> {
        let mut line = [0; 128];
        let mut len = 0;
        loop {
            let read = self
                .stream
                .read(&mut line[len..])
                .await
                .map_err(|_| Failure::Io)?;
            if read == 0 {
                self.cleaned = line[..len] == [CLEANED];
                return Err(Failure::Profile);
            }
            len += read;
            if let Some(end) = line[..len].iter().position(|&byte| byte == b'\n') {
                // The holder sends nothing more before it receives `G`.
                if end + 1 != len {
                    return Err(Failure::Protocol);
                }
                let home = std::str::from_utf8(&line[..end])
                    .map(PathBuf::from)
                    .map_err(|_| Failure::Profile)?;
                let named = home
                    .file_name()
                    .is_some_and(|name| name.as_encoded_bytes().starts_with(b"cataly-probe-"));
                if !named || home.parent() != Some(Path::new(TEMP_ROOT)) {
                    return Err(Failure::Profile);
                }
                return Ok(home);
            }
            if len == line.len() {
                return Err(Failure::Profile);
            }
        }
    }

    async fn go(&self, relay: &TcpListener, pin: &OwnedFd) -> Result<(), Failure> {
        let fds = [relay.as_fd(), pin.as_fd()];
        let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(2))];
        let mut rights = SendAncillaryBuffer::new(&mut space);
        if !rights.push(SendAncillaryMessage::ScmRights(&fds)) {
            return Err(Failure::Io);
        }
        let sent = self
            .stream
            .async_io(Interest::WRITABLE, || {
                net::sendmsg(
                    &self.stream,
                    &[IoSlice::new(&[GO])],
                    &mut rights,
                    SendFlags::empty(),
                )
                .map_err(io::Error::from)
            })
            .await
            .map_err(|_| Failure::Io)?;
        if sent != 1 {
            return Err(Failure::Io);
        }
        Ok(())
    }
}

// Half-closing is the abort request; a holder whose engine already exited
// is finishing anyway. An abandoned handshake may leave its unread home or
// status first, but the marker is always the holder's final byte. Success needs
// that byte (or none after an already consumed one), end of file and a
// normal exit. Missing evidence is only ever reported, never acted on: the
// controller signals neither the holder nor its group.
async fn settle(control: Control, child: &mut Child) -> Result<(), Failure> {
    let Control {
        mut stream,
        cleaned,
    } = control;
    let _ = stream.shutdown().await;
    let mut last = None;
    let mut total = 0;
    let ended = timeout(SETTLE, async {
        let mut chunk = [0; 64];
        while total <= MAX_PENDING {
            match stream.read(&mut chunk).await {
                Ok(0) => return true,
                Ok(read) => {
                    total += read;
                    last = chunk[..read].last().copied();
                }
                Err(_) => return false,
            }
        }
        false
    })
    .await
    .unwrap_or(false);
    let clean = ended
        && if cleaned {
            total == 0
        } else {
            last == Some(CLEANED)
        };
    let exited = timeout(SETTLE, child.wait())
        .await
        .is_ok_and(|status| status.is_ok_and(|status| status.code().is_some()));
    if clean && exited {
        Ok(())
    } else {
        Err(Failure::Cleanup)
    }
}

/// `own-local-home`. `Ok` only for a successful engine exit followed by a
/// complete cleanup; the marker reports cleanup whatever the engine did.
pub(crate) fn own_home(
    engine: &Path,
    session: &str,
    model: &str,
    destination: u16,
) -> io::Result<()> {
    let outcome = hold(engine, session, model, destination)?;
    send(CLEANED)?;
    outcome
}

fn denied() -> io::Error {
    io::ErrorKind::PermissionDenied.into()
}

fn send(byte: u8) -> io::Result<()> {
    if rustix::io::write(io::stderr(), &[byte])? != 1 {
        return Err(io::ErrorKind::WriteZero.into());
    }
    Ok(())
}

// The outer error means cleanup is unproven; the inner one is the turn's.
fn hold(engine: &Path, session: &str, model: &str, destination: u16) -> io::Result<io::Result<()>> {
    let checked = crate::probe::darwin::require_stdio_only()
        .and_then(|()| {
            net::sockopt::set_socket_nosigpipe(io::stderr(), true).map_err(io::Error::from)
        })
        .and_then(|()| {
            if valid(engine, session, model, destination) {
                Ok(())
            } else {
                Err(denied())
            }
        });
    if let Err(error) = checked {
        return Ok(Err(error));
    }
    let home = match crate::probe::workspace_home(TEMP_ROOT, None) {
        Ok(home) => home,
        Err(Failure::Cleanup) => return Err(io::Error::other("private home left behind")),
        Err(_) => return Ok(Err(io::Error::other("cannot create private home"))),
    };
    let outcome = serve(engine, home.path(), session, model, destination)?;
    home.close()?;
    Ok(outcome)
}

// Returns only once no engine is running; the port copies drop on return.
fn serve(
    engine: &Path,
    home: &Path,
    session: &str,
    model: &str,
    destination: u16,
) -> io::Result<io::Result<()>> {
    if let Err(error) = writeln!(io::stderr(), "{}", home.display()) {
        return Ok(Err(error));
    }
    let (relay, pin, port) = match receive(destination) {
        Ok(received) => received,
        Err(error) => return Ok(Err(error)),
    };
    let command = match crate::probe::darwin::local_command(
        engine,
        home,
        session,
        model,
        port,
        destination,
    ) {
        Ok(command) => command,
        Err(failure) => {
            if failure == Failure::Missing {
                let _ = send(MISSING);
            }
            return Ok(Err(io::Error::other("engine preflight failed")));
        }
    };
    let mut command = command.into_std();
    command
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::null());
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(error) => return Ok(Err(error)),
    };
    // From here every path reaps the engine before releasing anything.
    let watched = detach_stdio()
        .and_then(|()| send(STARTED))
        .and_then(|()| watch(&mut child));
    let outcome = match watched {
        Ok(Some(status)) => exited(status),
        Ok(None) | Err(_) => {
            abort(&mut child)?;
            Err(io::Error::other("engine aborted"))
        }
    };
    drop((pin, relay));
    Ok(outcome)
}

fn exited(status: ExitStatus) -> io::Result<()> {
    if status.success() {
        Ok(())
    } else {
        Err(io::Error::other("engine failed"))
    }
}

// The relay listener, then the controller's `::1` pin on the same port.
fn receive(destination: u16) -> io::Result<(OwnedFd, OwnedFd, u16)> {
    let control = io::stderr();
    let mut ready = [PollFd::new(&control, PollFlags::IN)];
    if retry_on_intr(|| poll(&mut ready, Some(&WAIT_GO)))? == 0 {
        return Err(io::ErrorKind::TimedOut.into());
    }
    let mut space = [MaybeUninit::uninit(); rustix::cmsg_space!(ScmRights(2))];
    let mut rights = RecvAncillaryBuffer::new(&mut space);
    let mut marker = [0];
    let message = retry_on_intr(|| {
        net::recvmsg(
            &control,
            &mut [IoSliceMut::new(&mut marker)],
            &mut rights,
            RecvFlags::empty(),
        )
    })?;
    let mut received = None;
    for item in rights.drain() {
        match item {
            RecvAncillaryMessage::ScmRights(mut fds) if received.is_none() => {
                let (Some(relay), Some(pin), None) = (fds.next(), fds.next(), fds.next()) else {
                    return Err(io::ErrorKind::InvalidData.into());
                };
                received = Some((relay, pin));
            }
            _ => return Err(io::ErrorKind::InvalidData.into()),
        }
    }
    let (relay, pin) = received.ok_or(io::ErrorKind::InvalidData)?;
    // Darwin has no MSG_CMSG_CLOEXEC. Nothing spawns before this.
    fcntl_setfd(&relay, FdFlags::CLOEXEC)?;
    fcntl_setfd(&pin, FdFlags::CLOEXEC)?;
    if message.bytes != 1 || marker != [GO] || message.flags.contains(ReturnFlags::CTRUNC) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let addr = SocketAddrV4::try_from(net::getsockname(&relay)?).map_err(|_| denied())?;
    let pinned = SocketAddrV6::try_from(net::getsockname(&pin)?).map_err(|_| denied())?;
    if net::sockopt::socket_type(&relay)? != SocketType::STREAM
        || net::sockopt::socket_type(&pin)? != SocketType::STREAM
        || *addr.ip() != Ipv4Addr::LOCALHOST
        || addr.port() == destination
        || *pinned.ip() != Ipv6Addr::LOCALHOST
        || pinned.port() != addr.port()
    {
        return Err(denied());
    }
    Ok((relay, pin, addr.port()))
}

// The engine holds the only RPC pipe ends, so its exit is the controller's
// end of file.
fn detach_stdio() -> io::Result<()> {
    let null = File::options().read(true).write(true).open("/dev/null")?;
    rustix::stdio::dup2_stdin(&null)?;
    rustix::stdio::dup2_stdout(&null)?;
    Ok(())
}

// Blocks until the engine exits or the controller closes, writes, or loses
// the control socket (`None`). A helper thread only observes the exit with
// WNOWAIT and reports it by closing its socket end; this thread alone
// signals and reaps the engine, so its PID stays reserved until then.
fn watch(child: &mut std::process::Child) -> io::Result<Option<ExitStatus>> {
    let (exit, notify) = std::os::unix::net::UnixStream::pair()?;
    let pid = Pid::from_child(child);
    std::thread::Builder::new().spawn(move || {
        let _ = retry_on_intr(|| {
            waitid(
                WaitId::Pid(pid),
                WaitIdOptions::EXITED | WaitIdOptions::NOWAIT,
            )
        });
        drop(notify);
    })?;
    let control = io::stderr();
    let mut ready = [
        PollFd::new(&exit, PollFlags::IN),
        PollFd::new(&control, PollFlags::IN),
    ];
    retry_on_intr(|| poll(&mut ready, None))?;
    if ready[0].revents().is_empty() {
        return Ok(None);
    }
    // An observer failure with the engine still running is an abort.
    child.try_wait()
}

// Still our unreaped direct child, so its PID cannot have been reused.
// Never release the home or the ports before the reap, however long it
// takes; the controller bounds only its own wait.
fn abort(child: &mut std::process::Child) -> io::Result<()> {
    let _ = child.kill();
    child.wait().map(drop)
}
