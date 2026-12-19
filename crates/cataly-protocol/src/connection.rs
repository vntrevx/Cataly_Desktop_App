//! Explicit `connect` launch mode. A failed opening never falls back to a
//! legacy request or carries a project path, prompt or approval.
use super::{Deadline, Fault, Reply, Request, read_reply, recv, request_frame, send};
use serde::{Deserialize, Serialize};
use std::fmt;
use std::io::{self, ErrorKind, Read, Write};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

#[cfg(test)]
mod tests;

/// Maximum encoded opening frame size in bytes, excluding the length prefix.
pub const OPENING_LIMIT: usize = 512;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum HostRole {
    Files,
    Engine,
    Sessions,
    Workspace,
    Local,
    LocalHistory,
    Recovery,
}

impl HostRole {
    /// Whether this platform ships the role, not a grant or a readiness check.
    pub fn supported_here(self) -> bool {
        match self {
            Self::Files | Self::Recovery => cfg!(any(target_os = "linux", target_os = "macos")),
            Self::Engine | Self::Sessions | Self::Workspace => cfg!(any(
                target_os = "linux",
                all(target_os = "macos", feature = "macos-probe")
            )),
            Self::Local => cfg!(any(
                target_os = "linux",
                all(target_os = "macos", feature = "macos-local")
            )),
            Self::LocalHistory => cfg!(target_os = "linux"),
        }
    }

    /// Whether a native launcher supplies a separate notification socket.
    /// The negotiated response, not this build preference, controls its use.
    pub fn uses_hints(self) -> bool {
        self.supported_here()
            && matches!(
                self,
                Self::Sessions | Self::Workspace | Self::Local | Self::LocalHistory
            )
    }

    pub(super) fn check_platform(self) -> io::Result<()> {
        // Other Unix targets have only the platform-neutral wire transport.
        if cfg!(any(target_os = "linux", target_os = "macos")) && !self.supported_here() {
            return Err(ErrorKind::Unsupported.into());
        }
        Ok(())
    }

    pub fn argument(self) -> &'static str {
        match self {
            Self::Files => "files",
            Self::Engine => "engine",
            Self::Sessions => "sessions",
            Self::Workspace => "workspace",
            Self::Local => "local",
            Self::LocalHistory => "local-history",
            Self::Recovery => "recovery",
        }
    }
}

#[derive(Serialize, Deserialize)]
enum Opening {
    Connect(HostRole),
}

/// Describes the running role, not authorization or engine availability.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Capabilities {
    pub role: HostRole,
    pub hints: bool,
    pub standby: bool,
    pub max_text: usize,
    pub max_review_files: usize,
    pub turn_limit: usize,
}

impl Capabilities {
    fn new(role: HostRole, hints: bool, standby: bool) -> io::Result<Self> {
        let local = matches!(role, HostRole::Local | HostRole::LocalHistory);
        let files = local || matches!(role, HostRole::Files | HostRole::Workspace);
        if (local && !hints)
            || (standby && (!local || cfg!(target_os = "macos")))
            || (hints
                && matches!(
                    role,
                    HostRole::Files | HostRole::Engine | HostRole::Recovery
                ))
        {
            return Err(ErrorKind::InvalidData.into());
        }
        Ok(Self {
            role,
            hints,
            standby,
            max_text: if files { super::MAX_TEXT } else { 0 },
            max_review_files: if files { super::MAX_REVIEW_FILES } else { 0 },
            turn_limit: if local { super::TURN_LIMIT } else { 0 },
        })
    }
}

/// Only on a fresh primary socket, after validating inherited descriptors.
/// Both sides require the same frame version. Business IDs still start at 1.
pub fn accept(
    stream: &mut (impl Read + Write),
    role: HostRole,
    hints: bool,
    standby: bool,
) -> io::Result<()> {
    role.check_platform()?;
    if cfg!(target_os = "macos") && standby {
        return Err(ErrorKind::Unsupported.into());
    }
    let Opening::Connect(expected) = recv(stream, 0, OPENING_LIMIT)?;
    if expected != role {
        return Err(ErrorKind::PermissionDenied.into());
    }
    send(
        stream,
        0,
        Capabilities::new(role, hints, standby)?,
        OPENING_LIMIT,
    )
}

/// Why a UI→host request produced no reply. It describes delivery of this
/// one IPC request, never whether the host or a model acted on it. Any
/// `Reply`, including a host-reported `Reply::Error(Fault::TooLarge)`, is a
/// reply, not a `CallError`.
#[derive(Debug)]
pub enum CallError {
    /// Rejected locally: the encoded frame exceeds the limit. Nothing was
    /// written, the ID was not spent, and the connection stays usable.
    TooLarge,
    /// The host cannot have the complete business frame: the connection
    /// was already closed, discovery or preflight failed, or no write
    /// reported any progress. The connection is closed.
    NotWritten(io::Error),
    /// Some or all of the frame was accepted by the OS, but no valid, complete
    /// reply followed. The host may have received and executed the request.
    /// The connection is closed. Never infer failure or resend automatically.
    Unconfirmed(io::Error),
}

impl fmt::Display for CallError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::TooLarge => f.write_str("request too large; not sent"),
            Self::NotWritten(error) => write!(f, "request not sent: {error}"),
            Self::Unconfirmed(error) => write!(f, "request delivery unconfirmed: {error}"),
        }
    }
}

impl std::error::Error for CallError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::TooLarge => None,
            Self::NotWritten(error) | Self::Unconfirmed(error) => Some(error),
        }
    }
}

/// Keeps the transport kind (`InvalidInput` for `TooLarge`, as in
/// `crate::call`) and wraps the evidence, which `get_ref` can recover.
impl From<CallError> for io::Error {
    fn from(error: CallError) -> Self {
        let kind = match &error {
            CallError::TooLarge => ErrorKind::InvalidInput,
            CallError::NotWritten(e) | CallError::Unconfirmed(e) => e.kind(),
        };
        io::Error::new(kind, error)
    }
}

/// One blocking, ordered stream. Constructing it performs no I/O. Use on a
/// worker thread. A transport error shuts down and closes the socket at once,
/// even while this value lives; `Reply::Error` does not.
/// A request too large to frame is neither written nor spends its ID, and
/// the stream stays usable: `call` returns `Reply::Error(Fault::TooLarge)`,
/// `call_with_evidence` returns `CallError::TooLarge`.
pub struct Connection {
    /// `None` once a transport failure closed the stream.
    socket: Option<UnixStream>,
    budget: Duration,
    expected: Option<HostRole>,
    channels: Option<(bool, bool)>,
    capabilities: Option<Capabilities>,
    next: u64,
}

impl Connection {
    pub fn new(socket: UnixStream, expected: HostRole, budget: Duration) -> Self {
        Self {
            socket: Some(socket),
            budget,
            expected: Some(expected),
            channels: None,
            capabilities: None,
            next: 1,
        }
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    pub(super) fn with_channels(mut self, hints: bool, standby: bool) -> Self {
        self.channels = Some((hints, standby));
        self
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    pub(super) fn primary_role(&self) -> Option<HostRole> {
        self.expected
    }

    /// A standby socket can resume observation, never negotiate a primary role.
    /// macOS does not support standby, even with `macos-local`.
    pub fn resume(socket: UnixStream, budget: Duration) -> io::Result<(Self, Reply)> {
        if cfg!(target_os = "macos") {
            return Err(ErrorKind::Unsupported.into());
        }
        let mut connection = Self {
            socket: Some(socket),
            budget,
            expected: None,
            channels: None,
            capabilities: None,
            next: 1,
        };
        let snapshot = connection.call(Request::ResumeTurns)?;
        if !matches!(snapshot, Reply::Turns(_)) {
            return Err(ErrorKind::PermissionDenied.into());
        }
        Ok((connection, snapshot))
    }

    /// Performs discovery once; `call` also does this lazily for primary sockets.
    pub fn negotiate(&mut self) -> io::Result<Capabilities> {
        if self.socket.is_none() {
            return Err(ErrorKind::NotConnected.into());
        }
        if let Some(caps) = self.capabilities {
            return Ok(caps);
        }
        self.expected.ok_or(ErrorKind::Unsupported)?;
        self.exchange(std::convert::identity, |_, caps, _| {
            caps.ok_or(ErrorKind::InvalidData.into())
        })
    }

    /// `call_with_evidence` without the evidence: a local `TooLarge` becomes
    /// `Reply::Error(Fault::TooLarge)` and transport errors are unwrapped.
    pub fn call(&mut self, request: Request) -> io::Result<Reply> {
        match self.call_with_evidence(request) {
            Ok(reply) => Ok(reply),
            Err(CallError::TooLarge) => Ok(Reply::Error(Fault::TooLarge)),
            Err(CallError::NotWritten(error) | CallError::Unconfirmed(error)) => Err(error),
        }
    }

    /// Sends `request` once and reports whether the host could have received
    /// it. Never resends; see `CallError`.
    pub fn call_with_evidence(&mut self, request: Request) -> Result<Reply, CallError> {
        self.exchange(CallError::NotWritten, |stream, _, next| {
            let id = *next;
            let frame = match request_frame(id, &request) {
                Ok(Some(frame)) => frame,
                Ok(None) => return Ok(None),
                Err(error) => return Err(CallError::NotWritten(error)),
            };
            *next = id
                .checked_add(1)
                .ok_or_else(|| CallError::NotWritten(ErrorKind::InvalidData.into()))?;
            // The deadline can report `TimedOut` for a write the OS accepted,
            // so the accepted byte count, not the error, decides.
            let before = stream.written();
            if let Err(error) = stream.write_all(&frame) {
                return Err(if stream.written() == before {
                    CallError::NotWritten(error)
                } else {
                    CallError::Unconfirmed(error)
                });
            }
            read_reply(stream, id, request)
                .map(Some)
                .map_err(CallError::Unconfirmed)
        })?
        .ok_or(CallError::TooLarge)
    }

    /// `lost` maps failures before `action` runs: a closed stream, an invalid
    /// budget or discovery. None of them writes a business frame.
    fn exchange<T, E>(
        &mut self,
        lost: fn(io::Error) -> E,
        action: impl FnOnce(&mut Deadline<'_>, Option<Capabilities>, &mut u64) -> Result<T, E>,
    ) -> Result<T, E> {
        let socket = self
            .socket
            .as_ref()
            .ok_or_else(|| lost(ErrorKind::NotConnected.into()))?;
        let mut next = self.next;
        let result = (|| {
            let expires = Instant::now()
                .checked_add(self.budget)
                .ok_or_else(|| lost(ErrorKind::InvalidInput.into()))?;
            let mut stream = Deadline::new(socket, expires);
            if let Some(role) = self.expected
                && self.capabilities.is_none()
            {
                let caps = discover(&mut stream, role, self.channels).map_err(lost)?;
                self.capabilities = Some(caps);
            }
            action(&mut stream, self.capabilities, &mut next)
        })();
        if result.is_ok() {
            self.next = next;
        } else {
            self.close();
        }
        result
    }

    fn close(&mut self) {
        if let Some(socket) = self.socket.take() {
            // Revoke duplicates too. On Darwin an already closed read half
            // can prevent a combined shutdown from closing the write half.
            #[cfg(target_os = "macos")]
            {
                let _ = socket.shutdown(Shutdown::Write);
                let _ = socket.shutdown(Shutdown::Read);
            }
            #[cfg(not(target_os = "macos"))]
            let _ = socket.shutdown(Shutdown::Both);
        }
    }
}

fn discover(
    stream: &mut Deadline<'_>,
    role: HostRole,
    channels: Option<(bool, bool)>,
) -> io::Result<Capabilities> {
    role.check_platform()?;
    send(stream, 0, Opening::Connect(role), OPENING_LIMIT)?;
    let caps: Capabilities = recv(stream, 0, OPENING_LIMIT)?;
    if caps != Capabilities::new(role, caps.hints, caps.standby)?
        || channels.is_some_and(|expected| expected != (caps.hints, caps.standby))
    {
        return Err(ErrorKind::InvalidData.into());
    }
    Ok(caps)
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.close();
    }
}
