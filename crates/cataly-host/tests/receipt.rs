#![cfg(any(target_os = "linux", target_os = "macos"))]

#[cfg(target_os = "linux")]
use cataly_protocol::{Fault, Reply, Request, call};
use std::{
    fs::{self, Permissions},
    os::unix::fs::{PermissionsExt, symlink},
    path::Path,
    process::Command,
};
#[cfg(target_os = "linux")]
use std::{
    os::{fd::OwnedFd, unix::net::UnixStream},
    process::Child,
    time::Duration,
};

const HOST: &str = env!("CARGO_BIN_EXE_cataly-host");
const SESSION: &str = "a1b2c3d4-0000-4000-8000-000000000000";

fn private_dir() -> tempfile::TempDir {
    tempfile::Builder::new()
        .permissions(Permissions::from_mode(0o700))
        .tempdir_in(fs::canonicalize("/tmp").unwrap())
        .unwrap()
}

fn record(state: &str) -> String {
    format!("{{\"session\":\"{SESSION}\",\"operation\":\"Sleep2AbortV1\",\"state\":{state}}}\n")
}

fn write_receipt(path: &Path, bytes: &str) {
    fs::write(path, bytes).unwrap();
    fs::set_permissions(path, Permissions::from_mode(0o600)).unwrap();
}

fn inspect(path: &Path, code: i32, stdout: &str, stderr: &str) {
    let output = Command::new(HOST)
        .arg("inspect-cancel")
        .arg(path)
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(code), "{output:?}");
    assert_eq!(String::from_utf8(output.stdout).unwrap(), stdout);
    assert_eq!(String::from_utf8(output.stderr).unwrap(), stderr);
}

fn inspect_state(path: &Path, code: i32, session: &str, state: &str) {
    inspect(
        path,
        code,
        &format!("session={session} retry=never {state}\n"),
        "",
    );
}

fn inspect_unavailable(path: &Path) {
    inspect(path, 2, "", "state=unavailable send=unknown retry=never\n");
}

#[test]
fn inspect_cancel_distinguishes_pending_unconfirmed_verified_and_truncated() {
    let dir = private_dir();
    let path = dir.path().join("receipt");
    let mut bytes = record("\"Pending\"");
    write_receipt(&path, &bytes);
    inspect_state(
        &path,
        2,
        SESSION,
        "state=pending send=unknown outcome=Unknown",
    );
    assert_eq!(fs::read_to_string(&path).unwrap(), bytes);

    let pending_len = bytes.len();
    for (verified, code) in [(false, 2), (true, 0)] {
        bytes.truncate(pending_len);
        bytes.push_str(&record(&format!(
            "{{\"Observed\":{{\"ended\":true,\"outcome\":\"Cancelled\",\
             \"abort_acknowledged\":true,\"storage_failed\":false,\"cleanup_failed\":false,\
             \"verified\":{verified}}}}}"
        )));
        write_receipt(&path, &bytes);
        inspect_state(
            &path,
            code,
            SESSION,
            &format!(
                "state=observed ended=true outcome=Cancelled abort_acknowledged=true \
                 storage_failed=false cleanup_failed=false verified={verified}"
            ),
        );
        assert_eq!(fs::read_to_string(&path).unwrap(), bytes);

        if verified {
            let truncated = bytes.strip_suffix('\n').unwrap();
            write_receipt(&path, truncated);
            inspect_unavailable(&path);
            assert_eq!(fs::read_to_string(&path).unwrap(), truncated);
        }
    }
}

#[test]
fn inspect_cancel_rejects_untrusted_receipt_paths() {
    let dir = private_dir();
    let path = dir.path().join("receipt");
    let link = dir.path().join("link");
    let bytes = record("\"Pending\"");
    write_receipt(&path, &bytes);
    symlink(&path, &link).unwrap();
    inspect_unavailable(&link);
    fs::set_permissions(&path, Permissions::from_mode(0o644)).unwrap();
    inspect_unavailable(&path);
    fs::set_permissions(&path, Permissions::from_mode(0o600)).unwrap();
    fs::hard_link(&path, dir.path().join("copy")).unwrap();
    inspect_unavailable(&path);
    assert_eq!(fs::read_to_string(&path).unwrap(), bytes);
}

#[test]
fn usage_advertises_only_supported_cancellation_commands() {
    let output = Command::new(HOST).output().unwrap();
    assert_eq!(output.status.code(), Some(2), "{output:?}");
    let usage = String::from_utf8(output.stderr).unwrap();
    assert!(usage.contains("cataly-host inspect-cancel /private/receipt"));
    assert_eq!(
        usage.contains("cataly-host probe-cancel "),
        cfg!(target_os = "linux")
    );
}

#[cfg(target_os = "linux")]
struct Reap(Child);

#[cfg(target_os = "linux")]
impl Drop for Reap {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[cfg(target_os = "linux")]
fn decide(path: &Path, consent: bool) -> (Reply, String, String) {
    const LIMIT: Duration = Duration::from_secs(5);
    let existed = path.symlink_metadata().is_ok();
    let (mut stream, peer) = UnixStream::pair().unwrap();
    stream.set_read_timeout(Some(LIMIT)).unwrap();
    stream.set_write_timeout(Some(LIMIT)).unwrap();
    let mut host = Reap(
        Command::new(HOST)
            .arg("engine")
            .arg(path.with_file_name("omp"))
            .arg(path)
            .stdin(OwnedFd::from(peer))
            .spawn()
            .unwrap(),
    );
    let Reply::Confirm { session, phrase } = call(&mut stream, 1, Request::PrepareCancel).unwrap()
    else {
        panic!("expected a confirmation");
    };
    assert_eq!(path.symlink_metadata().is_ok(), existed);
    assert!(!session.is_empty() && !phrase.is_empty());
    if !consent {
        inspect_unavailable(path);
    }
    let input = if consent {
        phrase.clone()
    } else {
        format!("{phrase}x")
    };
    let reply = call(&mut stream, 2, Request::Decide { input }).unwrap();
    assert!(host.0.wait().unwrap().success());
    (reply, session, phrase)
}

#[cfg(target_os = "linux")]
#[test]
fn denied_decision_creates_nothing() {
    let dir = private_dir();
    let path = dir.path().join("receipt");
    assert!(matches!(
        decide(&path, false).0,
        Reply::Error(Fault::NotSent)
    ));
    assert!(dir.path().read_dir().unwrap().next().is_none());
}

#[cfg(target_os = "linux")]
#[test]
fn confirmed_missing_engine_leaves_a_private_receipt_and_refuses_reuse() {
    let dir = private_dir();
    let path = dir.path().join("receipt");
    let (reply, session, phrase) = decide(&path, true);
    assert!(matches!(reply, Reply::Error(Fault::Missing)));
    assert_eq!(
        path.symlink_metadata().unwrap().permissions().mode() & 0o7777,
        0o600
    );
    let bytes = fs::read(&path).unwrap();
    let engine = path.with_file_name("omp");
    for secret in [
        phrase.as_bytes(),
        engine.as_os_str().as_encoded_bytes(),
        path.as_os_str().as_encoded_bytes(),
    ] {
        assert!(!bytes.windows(secret.len()).any(|window| window == secret));
    }
    inspect_state(
        &path,
        0,
        &session,
        "state=not-sent storage_failed=false cleanup_failed=false",
    );
    assert!(matches!(
        decide(&path, true).0,
        Reply::Error(Fault::Storage)
    ));
    assert_eq!(fs::read(&path).unwrap(), bytes);
    fs::write(&path, b"invalid receipt").unwrap();
    inspect_unavailable(&path);
}

#[cfg(target_os = "linux")]
#[test]
fn refuses_dangling_symlink_and_insecure_directory() {
    let dir = private_dir();
    let link = dir.path().join("receipt");
    let target = dir.path().join("missing-target");
    symlink(&target, &link).unwrap();
    assert!(matches!(
        decide(&link, true).0,
        Reply::Error(Fault::Storage)
    ));
    assert_eq!(fs::read_link(&link).unwrap(), target);
    assert!(!target.exists());
    let insecure = dir.path().join("insecure");
    fs::create_dir(&insecure).unwrap();
    fs::set_permissions(&insecure, Permissions::from_mode(0o755)).unwrap();
    let path = insecure.join("receipt");
    assert!(matches!(
        decide(&path, true).0,
        Reply::Error(Fault::Storage)
    ));
    assert!(insecure.read_dir().unwrap().next().is_none());
}
