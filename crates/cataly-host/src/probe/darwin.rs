//! Opt-in macOS workers, not App Sandbox enforcement.
//! `/usr/bin/sandbox-exec` applies a fixed Seatbelt profile and executes this
//! host as a trampoline. It checks the network, fork and file restrictions
//! in its own process and reports the role-specific marker before replacing
//! itself with OMP. Local turns may reach only a pinned loopback relay.
//!
//! Only the opt-in `macos-bundled-omp` build lets OMP read and map one
//! trusted addon beside its executable; the standard build never grants it.

use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{self, Error, ErrorKind, Write};
use std::net::{Ipv4Addr, Ipv6Addr, TcpListener, TcpStream, UdpSocket};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use super::sessions::CONFINED;

pub(super) const SANDBOX_EXEC: &str = "/usr/bin/sandbox-exec";
const PROFILE: &str = include_str!("darwin.sb");
// getcwd and Seatbelt both report the resolved temporary directory.
const TEMP: &str = "/private/tmp";
const PREFIX: &[u8] = b"cataly-probe-";
const LAUNCHER: &str = "diagnostic-exec";
// Inert for the host and for a test harness if fork were ever permitted.
const FORK_PROBE: &str = "--help";
// The exact sibling OMP's compiled loader tries once extraction into its
// natives directory fails. One file, never its directory.
#[cfg(feature = "macos-bundled-omp")]
const NATIVES: &str = if cfg!(target_arch = "aarch64") {
    "pi_natives.darwin-arm64.node"
} else {
    "pi_natives.darwin-x64.node"
};
// Host-to-trampoline opt-in, set only on the env-cleared Seatbelt launch.
// OMP's own environment is rebuilt from empty and never inherits it.
#[cfg(feature = "macos-bundled-omp")]
const BOUND: &str = "CATALY_BUNDLED_NATIVES";

/// Unspawned confined chain. Paths are preflighted here because a missing
/// engine would otherwise surface only as a sandboxed exec failure.
pub(super) fn command(
    engine: &Path,
    home: &Path,
    session: &str,
) -> Result<tokio::process::Command, super::Failure> {
    let (host, natives) = preflight(engine, home, session)?;
    let mut command = confined(&host, engine, home, natives.as_deref());
    command.arg(LAUNCHER).arg(engine).arg(session);
    Ok(command)
}

fn preflight(
    engine: &Path,
    home: &Path,
    session: &str,
) -> Result<(PathBuf, Option<PathBuf>), super::Failure> {
    use super::Failure;
    let natives = bind(engine, home).map_err(|error| {
        if error.kind() == ErrorKind::NotFound {
            Failure::Missing
        } else {
            Failure::Isolation
        }
    })?;
    if private_home(home).is_err() || !cataly_core::valid_session(session) {
        return Err(Failure::Profile);
    }
    cataly_protocol::trusted_executable(Path::new(SANDBOX_EXEC)).map_err(|_| Failure::Isolation)?;
    Ok((host().map_err(|_| Failure::Isolation)?, natives))
}

#[cfg(feature = "macos-local")]
pub(super) fn local_command(
    engine: &Path,
    home: &Path,
    session: &str,
    model: &str,
    port: u16,
    destination: u16,
) -> Result<tokio::process::Command, super::Failure> {
    if !valid_relay(model, port, destination) {
        return Err(super::Failure::Isolation);
    }
    let (host, natives) = preflight(engine, home, session)?;
    let mut command = relay_command(&host, engine, home, natives.as_deref(), port);
    command
        .arg("local-worker")
        .arg(engine)
        .arg(session)
        .arg(model)
        .arg(destination.to_string())
        .arg(port.to_string());
    Ok(command)
}

#[cfg(feature = "macos-local")]
fn valid_relay(model: &str, port: u16, destination: u16) -> bool {
    port >= 1024
        && port != destination
        && cataly_protocol::valid_provider_endpoint(destination, model)
}

/// Runs inside the Seatbelt child. Never falls back to an unconfined exec.
pub(crate) fn exec(engine: &Path, session: &str) -> io::Result<()> {
    let (home, bundled) = verify_confinement(engine, session)?;
    enter(
        CONFINED,
        super::prepare_diagnostic(engine, &home, session, bundled),
    )
}

pub(super) fn require_stdio_only() -> io::Result<()> {
    if !extra_fds()?.is_empty() {
        return Err(Error::other("inherited file descriptor present"));
    }
    Ok(())
}

fn verify_confinement(engine: &Path, session: &str) -> io::Result<(PathBuf, bool)> {
    require_stdio_only()?;
    if rustix::process::geteuid() != rustix::process::getuid() {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let home = std::env::current_dir()?;
    private_home(&home)?;
    if !cataly_core::valid_session(session) || normal(engine).as_os_str() != engine.as_os_str() {
        return Err(ErrorKind::InvalidInput.into());
    }
    // Re-verify the host's decision; it must match the profile's grant.
    let natives = bind(engine, &home)?;
    #[cfg(feature = "macos-bundled-omp")]
    if natives.is_some() != std::env::var_os(BOUND).is_some_and(|value| value == "1") {
        return Err(ErrorKind::PermissionDenied.into());
    }
    confinement(&home, &host()?)?;
    Ok((home, natives.is_some()))
}

fn enter(marker: &[u8], command: tokio::process::Command) -> io::Result<()> {
    use std::os::unix::process::CommandExt;
    let mut stdout = io::stdout().lock();
    stdout.write_all(marker)?;
    stdout.flush()?;
    drop(stdout);
    Err(command.into_std().exec())
}

#[cfg(feature = "macos-local")]
pub(crate) fn local_exec(
    engine: &Path,
    session: &str,
    model: &str,
    port: u16,
    destination: u16,
) -> io::Result<()> {
    if !valid_relay(model, port, destination) {
        return Err(ErrorKind::InvalidInput.into());
    }
    let (home, bundled) = verify_confinement(engine, session)?;
    // No model request or discovery is permitted on this direct path.
    verify_relay(port, destination)?;
    enter(
        super::local::MARKER,
        super::prepare_ephemeral(
            engine,
            &home,
            session,
            &format!("cataly-local/{model}"),
            bundled,
        ),
    )
}

#[cfg(any(test, feature = "macos-local"))]
fn verify_relay(port: u16, destination: u16) -> io::Result<()> {
    let timeout = std::time::Duration::from_millis(300);
    for addr in [
        (Ipv4Addr::LOCALHOST, destination).into(),
        (Ipv6Addr::LOCALHOST, destination).into(),
        (Ipv4Addr::new(127, 0, 0, 2), port).into(),
    ] {
        refused(
            TcpStream::connect_timeout(&addr, timeout),
            "non-relay connection",
        )?;
    }
    Ok(())
}

#[cfg(any(test, feature = "macos-local"))]
pub(super) fn pin_v6(port: u16) -> io::Result<std::os::fd::OwnedFd> {
    use rustix::{
        io::{FdFlags, fcntl_setfd},
        net::{AddressFamily, SocketType, bind, socket},
    };
    let fd = socket(AddressFamily::INET6, SocketType::STREAM, None)?;
    fcntl_setfd(&fd, FdFlags::CLOEXEC)?;
    let address = std::net::SocketAddrV6::new(Ipv6Addr::LOCALHOST, port, 0, 0);
    bind(&fd, &address)?;
    // Seatbelt includes ::1 in localhost. Prove exclusive ownership before
    // launch, rather than inferring it from a failed or timed-out connect.
    // Neither parent ever calls listen on this socket.
    match TcpListener::bind(address) {
        Err(error) if error.kind() == ErrorKind::AddrInUse => Ok(fd),
        Err(error) => Err(error),
        Ok(_) => Err(Error::other("IPv6 relay port is reusable")),
    }
}

// Seatbelt literal rules use the kernel's spelling even on case-folding
// volumes. Reject aliases before reporting confinement to the parent.
pub(super) fn check_engine(path: &Path) -> io::Result<()> {
    trusted_engine(path).map(drop)
}

/// The engine, then the addon an opt-in build grants beside it. An absent
/// addon is no grant; any other untrusted state rejects the installation.
pub(super) fn trusted_engine(path: &Path) -> io::Result<Option<PathBuf>> {
    cataly_protocol::trusted_executable(path)?;
    let engine = exact(path)?;
    #[cfg(feature = "macos-bundled-omp")]
    {
        natives(path, engine.metadata()?.uid())
    }
    #[cfg(not(feature = "macos-bundled-omp"))]
    {
        drop(engine);
        Ok(None)
    }
}

// The worker can write its home. It must never map code from there.
fn bind(engine: &Path, home: &Path) -> io::Result<Option<PathBuf>> {
    let natives = trusted_engine(engine)?;
    if natives
        .as_deref()
        .is_some_and(|path| path.starts_with(home))
    {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(natives)
}

fn exact(path: &Path) -> io::Result<File> {
    use rustix::fs::{Mode, OFlags, getpath, open};
    let fd = open(
        path,
        OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW_ANY | OFlags::NONBLOCK | OFlags::NOCTTY,
        Mode::empty(),
    )?;
    if getpath(&fd)?.as_bytes() != path.as_os_str().as_encoded_bytes() {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(fd.into())
}

// The sibling shares the engine's verified directory. Present in any form,
// including a dangling link or a case-folded alias, it must be trusted;
// that failure is never reported as a missing engine.
#[cfg(feature = "macos-bundled-omp")]
fn natives(engine: &Path, owner: u32) -> io::Result<Option<PathBuf>> {
    let path = engine.with_file_name(NATIVES);
    if let Err(error) = path.symlink_metadata()
        && error.kind() == ErrorKind::NotFound
    {
        return Ok(None);
    }
    let meta = exact(&path)
        .and_then(|file| file.metadata())
        .map_err(|_| Error::from(ErrorKind::PermissionDenied))?;
    let me = rustix::process::geteuid().as_raw();
    if !trusted_natives(
        owner,
        me,
        meta.is_file(),
        meta.uid(),
        meta.mode(),
        meta.nlink(),
    ) {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(Some(path))
}

// The engine's policy without the execute bit: a single-name regular file
// with no writer beyond the engine's own. A root engine needs a root addon.
#[cfg(feature = "macos-bundled-omp")]
fn trusted_natives(owner: u32, me: u32, regular: bool, uid: u32, mode: u32, links: u64) -> bool {
    regular && links == 1 && mode & 0o6022 == 0 && (uid == 0 || (uid == me && owner != 0))
}

/// `natives` replaces the neutral engine binding only for a trusted addon.
fn confined(
    host: &Path,
    engine: &Path,
    home: &Path,
    natives: Option<&Path>,
) -> tokio::process::Command {
    let mut command = bindings(host, engine, home, natives);
    command.arg("-p").arg(PROFILE).arg(host);
    command
}

#[cfg(any(test, feature = "macos-local"))]
fn relay_command(
    host: &Path,
    engine: &Path,
    home: &Path,
    natives: Option<&Path>,
    port: u16,
) -> tokio::process::Command {
    const LOCAL: &str = concat!(
        include_str!("darwin.sb"),
        "\n(allow network-outbound (remote tcp (param \"RELAY\")))\n"
    );
    let mut command = bindings(host, engine, home, natives);
    command
        .arg("-D")
        .arg(format!("RELAY=localhost:{port}"))
        .arg("-p")
        .arg(LOCAL)
        .arg(host);
    command
}

fn bindings(
    host: &Path,
    engine: &Path,
    home: &Path,
    natives: Option<&Path>,
) -> tokio::process::Command {
    let mut command = tokio::process::Command::new(SANDBOX_EXEC);
    command
        .env_clear()
        .current_dir(home)
        .arg("-D")
        .arg(param("HOME", home))
        .arg("-D")
        .arg(param("ENGINE", engine))
        .arg("-D")
        .arg(param("NATIVES", natives.unwrap_or(engine)))
        .arg("-D")
        .arg(param("HOST", host));
    #[cfg(feature = "macos-bundled-omp")]
    if natives.is_some() {
        command.env(BOUND, "1");
    }
    command
}

fn param(key: &str, path: &Path) -> OsString {
    let mut value = OsString::with_capacity(key.len() + 1 + path.as_os_str().len());
    value.push(key);
    value.push("=");
    value.push(path);
    value
}

// Seatbelt compares resolved paths. Drop `.` and repeated separators; the
// trusted-executable check rejects `..` and every symbolic link component.
fn normal(path: &Path) -> PathBuf {
    path.components().collect()
}

pub(super) fn host() -> io::Result<PathBuf> {
    let host = normal(&std::env::current_exe()?);
    cataly_protocol::trusted_executable(&host)?;
    Ok(host)
}

fn private_home(home: &Path) -> io::Result<()> {
    let named = home
        .file_name()
        .is_some_and(|name| name.as_encoded_bytes().starts_with(PREFIX));
    if !named
        || home.parent() != Some(Path::new(TEMP))
        || normal(home).as_os_str() != home.as_os_str()
    {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let meta = home.symlink_metadata()?;
    if !meta.is_dir()
        || meta.uid() != rustix::process::getuid().as_raw()
        || meta.mode() & 0o7777 != 0o700
    {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(())
}

// Darwin lists the calling process's descriptor table under devfs /dev/fd.
fn extra_fds() -> io::Result<Vec<i32>> {
    use rustix::fs::{Dir, Mode, OFlags, fstatfs, open};
    use std::os::fd::AsRawFd;

    let fd = open(
        "/dev/fd",
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::NOFOLLOW,
        Mode::empty(),
    )?;
    let kind = fstatfs(&fd)?.f_fstypename.map(|c| c as u8);
    if !kind.starts_with(b"devfs\0") && !kind.starts_with(b"fdesc\0") {
        return Err(Error::other("descriptor table unavailable"));
    }
    let mut dir = Dir::new(fd)?;
    let own = dir.fd()?.as_raw_fd();
    let mut extra = Vec::new();
    while let Some(entry) = dir.read() {
        let entry = entry?;
        let name = entry.file_name().to_bytes();
        if name == b"." || name == b".." {
            continue;
        }
        let n: i32 = std::str::from_utf8(name)
            .ok()
            .and_then(|s| s.parse().ok())
            .ok_or_else(|| Error::new(ErrorKind::InvalidData, "unexpected fd table entry"))?;
        if n > 2 && n != own {
            extra.push(n);
        }
    }
    Ok(extra)
}

// Seatbelt exposes no enforcement status. Observe each control in this
// process, after a positive control shows the granted home is usable.
fn confinement(home: &Path, host: &Path) -> io::Result<()> {
    let witness = home.join(".cataly-confined");
    drop(
        File::options()
            .write(true)
            .create_new(true)
            .open(&witness)?,
    );
    fs::remove_file(&witness)?;

    refused(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)), "IPv4 socket")?;
    // A bind denial does not by itself prove outbound TCP is restricted.
    refused(
        TcpStream::connect_timeout(
            &(Ipv4Addr::LOCALHOST, 1).into(),
            std::time::Duration::from_millis(200),
        ),
        "outbound TCP",
    )?;
    refused(UdpSocket::bind((Ipv6Addr::LOCALHOST, 0)), "IPv6 socket")?;
    refused(File::open("/private/etc/passwd"), "read outside home")?;

    let mut name = home.file_name().unwrap_or_default().to_owned();
    name.push(".escape");
    let escape = Path::new(TEMP).join(name);
    let created = File::options().write(true).create_new(true).open(&escape);
    if created.is_ok() {
        let _ = fs::remove_file(&escape);
    }
    refused(created, "write outside home")?;

    // Pre-open stdio so a spawn error can only come from creating the process.
    let null = File::options().read(true).write(true).open("/dev/null")?;
    let spawned = std::process::Command::new(host)
        .arg(FORK_PROBE)
        .env_clear()
        .stdin(null.try_clone()?)
        .stdout(null.try_clone()?)
        .stderr(null)
        .spawn();
    match spawned {
        Ok(mut child) => {
            let _ = child.kill();
            let _ = child.wait();
            Err(Error::other("fork not refused"))
        }
        Err(error) => refused::<()>(Err(error), "fork"),
    }
}

fn refused<T>(result: io::Result<T>, what: &str) -> io::Result<()> {
    match result {
        Err(error) if error.kind() == ErrorKind::PermissionDenied => Ok(()),
        Err(error) => Err(Error::new(
            error.kind(),
            format!("{what} failed without a sandbox denial: {error}"),
        )),
        Ok(_) => Err(Error::other(format!("{what} not refused"))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::Permissions;
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::PermissionsExt;

    const CHILD: &str = "CATALY_DARWIN_CONFINED_CHILD";
    const SIBLING: &str = "CATALY_DARWIN_SIBLING_FIXTURE";

    fn private() -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix("cataly-probe-")
            .permissions(Permissions::from_mode(0o700))
            .tempdir_in(TEMP)
            .unwrap()
    }

    #[test]
    fn profile_refuses_network_fork_and_outside_files_in_a_real_child() {
        exercise_profile(None);
    }

    #[test]
    fn only_the_private_loopback_relay_is_reachable() {
        let relay = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let port = relay.local_addr().unwrap().port();
        let _v6 = pin_v6(port).unwrap();
        let other = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        exercise_profile(Some((port, other.local_addr().unwrap().port())));
        assert_eq!(
            TcpListener::bind((Ipv6Addr::LOCALHOST, port))
                .unwrap_err()
                .kind(),
            ErrorKind::AddrInUse
        );
        relay.set_nonblocking(true).unwrap();
        assert!(relay.accept().unwrap().1.ip().is_loopback());
        other.set_nonblocking(true).unwrap();
        assert_eq!(other.accept().unwrap_err().kind(), ErrorKind::WouldBlock);
    }

    fn exercise_profile(ports: Option<(u16, u16)>) {
        let home = private();
        let sibling = private();
        let sample = sibling.path().join("outside");
        fs::write(&sample, b"synthetic").unwrap();
        assert_eq!(fs::read(&sample).unwrap(), b"synthetic");
        let host = fs::canonicalize(std::env::current_exe().unwrap()).unwrap();
        let (_, module) = module_path!().split_once("::").unwrap();
        let engine = Path::new("/usr/bin/true");
        let launch = if let Some((port, other)) = ports {
            let mut command = relay_command(&host, engine, home.path(), None, port);
            command
                .env("CATALY_TEST_PORT", port.to_string())
                .env("CATALY_TEST_OTHER", other.to_string());
            command
        } else {
            confined(&host, engine, home.path(), None)
        };
        let output = launch
            .into_std()
            .arg("--exact")
            .arg(format!("{module}::inside"))
            .args([
                "--ignored",
                "--test-threads=1",
                "--nocapture",
                "--color=never",
            ])
            .env(CHILD, "1")
            .env(SIBLING, &sample)
            .output()
            .unwrap();
        let log = || {
            format!(
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            )
        };
        assert!(
            output.status.success(),
            "confined child {}: {}",
            output.status,
            log()
        );
        // A filter that matched nothing would also exit successfully.
        assert!(home.path().join("passed").is_file(), "{}", log());
        let mut escape = home.path().file_name().unwrap().to_owned();
        escape.push(".escape");
        assert!(!Path::new(TEMP).join(escape).exists());
    }

    #[test]
    #[ignore = "runs only inside the Seatbelt child of the test above"]
    fn inside() {
        if std::env::var_os(CHILD).is_none() {
            return;
        }
        let home = std::env::current_dir().unwrap();
        private_home(&home).unwrap();
        // Exercise the same post-Seatbelt preflight as diagnostic-exec,
        // not merely the network and filesystem controls that follow it.
        let extra = extra_fds().expect("read confined descriptor table");
        assert!(extra.is_empty(), "unexpected descriptors: {extra:?}");
        let executable = host().expect("revalidate confined host");
        let natives = bind(Path::new("/usr/bin/true"), &home).expect("revalidate confined engine");
        assert!(natives.is_none());
        confinement(&home, &executable).unwrap();
        if let Ok(port) = std::env::var("CATALY_TEST_PORT") {
            let port: u16 = port.parse().unwrap();
            let other: u16 = std::env::var("CATALY_TEST_OTHER").unwrap().parse().unwrap();
            let timeout = std::time::Duration::from_secs(1);
            TcpStream::connect_timeout(&(Ipv4Addr::LOCALHOST, port).into(), timeout)
                .expect("connect to the relay");
            verify_relay(port, other).unwrap();
            // The parent proves exclusion before and after this test. A
            // non-listening port may silently drop a SYN instead of resetting.
            let denied = TcpStream::connect_timeout(&(Ipv6Addr::LOCALHOST, port).into(), timeout)
                .expect_err("unexpected listener on the pinned IPv6 port");
            assert!(
                matches!(
                    denied.kind(),
                    ErrorKind::ConnectionRefused
                        | ErrorKind::PermissionDenied
                        | ErrorKind::TimedOut
                ),
                "unexpected result for the IPv6 pin: {denied}"
            );
            refused(
                UdpSocket::bind((Ipv4Addr::LOCALHOST, port)),
                "UDP on relay port",
            )
            .unwrap();
        }
        // A readable root descriptor must not grant access to its children.
        use rustix::fs::{Mode, OFlags, openat};
        let root = File::open("/").unwrap();
        assert!(
            fs::read_dir("/")
                .unwrap()
                .next()
                .transpose()
                .unwrap()
                .is_some()
        );
        refused(
            openat(
                &root,
                "private/etc/passwd",
                OFlags::RDONLY | OFlags::CLOEXEC,
                Mode::empty(),
            )
            .map_err(io::Error::from),
            "relative read from root",
        )
        .unwrap();
        for path in ["/private", TEMP] {
            refused(fs::read_dir(path), "child directory listing").unwrap();
        }
        let sibling = std::env::var_os(SIBLING).unwrap();
        refused(File::open(sibling), "other private home").unwrap();
        let data = Path::new("/System/Volumes/Data/private/etc/passwd");
        if data.try_exists().unwrap() {
            refused(File::open(data), "data-volume alias").unwrap();
        }
        File::create(home.join("passed")).unwrap();
    }

    #[test]
    fn descriptor_table_reports_open_files() {
        let file = File::open("/dev/null").unwrap();
        assert!(extra_fds().unwrap().contains(&file.as_raw_fd()));
    }

    #[test]
    fn missing_engine_is_distinct_from_isolation() {
        let home = private();
        let engine = home.path().join("absent/omp");
        let session = super::super::session_id().unwrap();
        assert_eq!(
            command(&engine, home.path(), &session).err(),
            Some(super::super::Failure::Missing)
        );
    }

    #[test]
    fn home_must_be_a_private_resolved_temporary_directory() {
        let home = private();
        let session = super::super::session_id().unwrap();
        let engine = Path::new("/usr/bin/true");
        let aliased = Path::new("/tmp").join(home.path().file_name().unwrap());
        assert_eq!(
            command(engine, &aliased, &session).err(),
            Some(super::super::Failure::Profile)
        );
        fs::set_permissions(home.path(), Permissions::from_mode(0o750)).unwrap();
        assert_eq!(
            command(engine, home.path(), &session).err(),
            Some(super::super::Failure::Profile)
        );
    }

    #[cfg(feature = "macos-bundled-omp")]
    fn rustc(dir: &Path, kind: &str, source: &str, out: &Path, link: &[&std::ffi::OsStr]) {
        let src = dir.join(format!("{kind}.rs"));
        fs::write(&src, source).unwrap();
        let mut arg = OsString::from("link-arg=-Wl");
        for part in link {
            arg.push(",");
            arg.push(part);
        }
        let build =
            std::process::Command::new(std::env::var_os("RUSTC").unwrap_or_else(|| "rustc".into()))
                .args(["--edition=2024", "--crate-type", kind, "--crate-name"])
                .arg(format!("cataly_natives_{kind}"))
                .arg("-C")
                .arg(arg)
                .arg(&src)
                .arg("-o")
                .arg(out)
                .output()
                .unwrap();
        assert!(
            build.status.success(),
            "{kind} fixture: {}",
            String::from_utf8_lossy(&build.stderr)
        );
    }

    // dyld must map a needed library before `main`, so a confined start is
    // evidence of the read and executable-mapping grant, not just a stat.
    #[cfg(feature = "macos-bundled-omp")]
    #[test]
    fn bundled_natives_are_mapped_only_when_bound() {
        let work = tempfile::tempdir_in(TEMP).unwrap();
        let bin = work.path().join("bin");
        fs::create_dir(&bin).unwrap();
        fs::set_permissions(&bin, Permissions::from_mode(0o700)).unwrap();
        let addon = bin.join(NATIVES);
        let engine = bin.join("omp");
        // Inert sources, both built before any sandbox applies.
        rustc(
            work.path(),
            "cdylib",
            "",
            &addon,
            &[std::ffi::OsStr::new("-install_name"), addon.as_os_str()],
        );
        rustc(
            work.path(),
            "bin",
            "fn main() {}\n",
            &engine,
            &[std::ffi::OsStr::new("-needed_library"), addon.as_os_str()],
        );
        // Independent of the developer's umask.
        fs::set_permissions(&addon, Permissions::from_mode(0o644)).unwrap();
        fs::set_permissions(&engine, Permissions::from_mode(0o700)).unwrap();
        let bound = trusted_engine(&engine).unwrap();
        assert_eq!(bound.as_deref(), Some(addon.as_path()));

        let home = private();
        let run = |natives: Option<&Path>| {
            confined(&engine, &engine, home.path(), natives)
                .into_std()
                .stdin(std::process::Stdio::null())
                .output()
                .unwrap()
        };
        let mapped = run(bound.as_deref());
        assert!(
            mapped.status.success(),
            "bound fixture {}: {}",
            mapped.status,
            String::from_utf8_lossy(&mapped.stderr)
        );
        let refused = run(None);
        let log = String::from_utf8_lossy(&refused.stderr);
        assert!(!refused.status.success(), "{log}");
        assert!(log.contains(NATIVES), "{log}");

        // The unbound case also denies reading the library. Make the same
        // library readable as part of HOME to isolate the map restriction.
        // Keep the executable outside this writable tree.
        let outside = work.path().join("needs-addon");
        fs::rename(&engine, &outside).unwrap();
        let writable = confined(&outside, &outside, &bin, None)
            .into_std()
            .stdin(std::process::Stdio::null())
            .output()
            .unwrap();
        let log = String::from_utf8_lossy(&writable.stderr);
        assert!(!writable.status.success(), "{log}");
        assert!(log.contains(NATIVES), "{log}");
    }

    #[cfg(feature = "macos-bundled-omp")]
    #[test]
    fn bundled_natives_never_widen_writers() {
        let me = 501;
        let file = |owner, uid, mode, links| trusted_natives(owner, me, true, uid, mode, links);
        assert!(file(me, me, 0o644, 1));
        assert!(file(me, 0, 0o755, 1));
        assert!(file(0, 0, 0o444, 1));
        // A root engine must not trust an addon its user can replace.
        assert!(!file(0, me, 0o644, 1));
        assert!(!file(me, 502, 0o644, 1));
        for mode in [0o664, 0o646, 0o2644, 0o4644] {
            assert!(!file(me, me, mode, 1), "{mode:o}");
        }
        assert!(!file(me, me, 0o644, 2));
        assert!(!trusted_natives(me, me, false, me, 0o644, 1));
    }

    #[cfg(feature = "macos-bundled-omp")]
    #[test]
    fn bundled_natives_in_the_writable_home_are_isolation() {
        let home = private();
        let engine = home.path().join("omp");
        fs::copy("/usr/bin/true", &engine).unwrap();
        fs::set_permissions(&engine, Permissions::from_mode(0o700)).unwrap();
        let addon = home.path().join(NATIVES);
        fs::write(&addon, b"inert").unwrap();
        fs::set_permissions(&addon, Permissions::from_mode(0o644)).unwrap();
        assert_eq!(
            trusted_engine(&engine).unwrap().as_deref(),
            Some(addon.as_path())
        );
        let session = super::super::session_id().unwrap();
        assert_eq!(
            command(&engine, home.path(), &session).err(),
            Some(super::super::Failure::Isolation)
        );
    }
}
