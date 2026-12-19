//! A non-SDK client's view of v2. Replay the documented payloads against the
//! real host; don't generate expectations with the codec under test.
#![cfg(any(target_os = "macos", target_os = "linux"))]

use rustix::net::sockopt::{
    set_socket_recv_buffer_size, set_socket_send_buffer_size, socket_recv_buffer_size,
    socket_send_buffer_size,
};
use serde::Deserialize;
use serde_json::{Value, json, value::RawValue};
use std::{
    fmt::Write as _,
    fs,
    io::{ErrorKind, Read, Write},
    net::Shutdown,
    os::{
        fd::OwnedFd,
        unix::{fs::PermissionsExt, net::UnixStream},
    },
    panic::{AssertUnwindSafe, catch_unwind, resume_unwind},
    path::Path,
    process::{Child, Command, ExitStatus, Stdio},
    sync::mpsc,
    thread,
    time::Duration,
};

#[path = "support/host_path.rs"]
mod host_path;
use host_path::test_host;

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Step<'a> {
    Send(#[serde(borrow)] &'a RawValue),
    Receive(#[serde(borrow)] &'a RawValue),
    Utf8(String),
    // Harness-only: replace note.txt once in the review test's owned tempdir.
    // The marker has no path, content or command and is never sent over IPC.
    #[serde(rename = "replace_review_sample")]
    ReplaceReviewSample(()),
}

const BUDGET: Option<Duration> = Some(Duration::from_secs(5));

// A big-endian length prefix, split so the host must reassemble the header.
fn write_frame(client: &mut UnixStream, body: &[u8]) {
    let header = (body.len() as u32).to_be_bytes();
    client.write_all(&header[..1]).unwrap();
    client.write_all(&header[1..]).unwrap();
    client.write_all(body).unwrap();
}

fn frame_len(client: &mut UnixStream) -> usize {
    let mut size = [0; 4];
    client.read_exact(&mut size).unwrap();
    u32::from_be_bytes(size) as usize
}

// Check the declared length before allocating for the body.
fn expect_frame(client: &mut UnixStream, expected: &[u8], context: &str) {
    assert_eq!(frame_len(client), expected.len(), "{context}: frame size");
    let mut body = vec![0; expected.len()];
    client.read_exact(&mut body).unwrap();
    assert_eq!(body, expected, "{context}: payload");
}

fn read_frame(client: &mut UnixStream, limit: usize) -> Vec<u8> {
    let len = frame_len(client);
    assert!(len <= limit, "reply frame of {len} bytes exceeds {limit}");
    let mut body = vec![0; len];
    client.read_exact(&mut body).unwrap();
    body
}

fn control() -> (UnixStream, UnixStream) {
    let (client, peer) = UnixStream::pair().unwrap();
    client.set_read_timeout(BUDGET).unwrap();
    client.set_write_timeout(BUDGET).unwrap();
    (client, peer)
}

fn start_host(role: &str, root: &Path) -> (UnixStream, Child) {
    let (client, peer) = control();
    (client, start_host_on(role, root, peer))
}

fn start_host_on(role: &str, root: &Path, peer: UnixStream) -> Child {
    let mut host = Command::new(test_host().as_os_str());
    host.env_clear().current_dir("/").args(["connect", role]);
    if matches!(role, "engine" | "recovery") {
        host.arg(root);
    } else if role == "workspace" {
        // No hint socket or usable engine. File operations must be independent.
        host.arg(root.join("missing-omp")).stdout(Stdio::null());
    }
    host.stdin(Stdio::from(OwnedFd::from(peer)))
        .spawn()
        .unwrap()
}

fn replay(role: &str, root: &Path, fixture: &str) {
    replay_steps(role, root, fixture, None);
}

fn replay_steps(
    role: &str,
    root: &Path,
    fixture: &str,
    mut review_dir: Option<&tempfile::TempDir>,
) {
    let (mut client, child) = start_host(role, root);
    let data = fixture.replace("\"$ROOT\"", &serde_json::to_string(root).unwrap());
    for (n, line) in data.lines().enumerate() {
        match serde_json::from_str::<Step>(line).unwrap() {
            Step::Send(raw) => write_frame(&mut client, raw.get().as_bytes()),
            Step::Receive(raw) => expect_frame(
                &mut client,
                raw.get().as_bytes(),
                &format!("{role} line {}", n + 1),
            ),
            Step::Utf8(text) => expect_frame(
                &mut client,
                text.as_bytes(),
                &format!("{role} line {}", n + 1),
            ),
            Step::ReplaceReviewSample(()) => {
                let dir = review_dir.take().expect("expected one review mutation");
                fs::write(dir.path().join("note.txt"), "새 한글\r\n").unwrap();
            }
        }
    }
    finish(role, client, child);
}

fn finish(role: &str, mut client: UnixStream, mut child: Child) {
    match client.shutdown(Shutdown::Write) {
        Ok(()) => {}
        // The one-shot engine may close after its checked reply, before
        // the client's half-close. Still require EOF and a clean host exit.
        Err(error) if role == "engine" && error.kind() == ErrorKind::NotConnected => {}
        Err(error) => panic!("{role}: shutdown write: {error}"),
    }
    assert_eq!(client.read(&mut [0]).unwrap(), 0);
    assert!(child.wait().unwrap().success());
}

fn wait_after_disconnect(mut child: Child) -> ExitStatus {
    use rustix::process::{Pid, WaitId, WaitIdOptions, waitid};

    let pid = Pid::from_child(&child);
    let (notify, exit) = mpsc::channel();
    let observed = thread::scope(|scope| {
        scope.spawn(move || {
            // Leave the PID reserved until the test reaps the child, even
            // if the timeout races with process exit.
            let observed = rustix::io::retry_on_intr(|| {
                waitid(
                    WaitId::Pid(pid),
                    WaitIdOptions::EXITED | WaitIdOptions::NOWAIT,
                )
            })
            .map(|status| status.is_some());
            let _ = notify.send(observed);
        });
        let observed = exit.recv_timeout(BUDGET.unwrap());
        if !matches!(observed, Ok(Ok(true))) {
            child.kill().unwrap();
        }
        observed
    });
    let status = child.wait().unwrap();
    assert!(
        observed
            .expect("host did not exit after the client disconnected")
            .expect("waitid failed"),
        "waitid did not report host exit"
    );
    status
}

// One v2 envelope each way; returns the reply body. The handshake reply is
// small; any raw frame is read separately.
fn call(client: &mut UnixStream, id: &mut u64, body: Value) -> Value {
    let request = json!({"version": 2, "id": *id, "body": body});
    write_frame(client, request.to_string().as_bytes());
    read_reply(client, id)
}

fn read_reply(client: &mut UnixStream, id: &mut u64) -> Value {
    let limit = if *id == 0 { 512 } else { 192 << 10 };
    let mut reply: Value = serde_json::from_slice(&read_frame(client, limit)).unwrap();
    assert_eq!((&reply["version"], &reply["id"]), (&json!(2), &json!(*id)));
    *id += 1;
    reply["body"].take()
}

#[cfg(any(target_os = "linux", feature = "macos-probe"))]
fn hint(hints: &mut UnixStream) {
    let mut byte = [0];
    hints.read_exact(&mut byte).unwrap();
    assert_eq!(byte, [1], "session change hint");
}

#[test]
fn files_v2_native_client() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fs::write(root.join("note.txt"), "한글\r\n").unwrap();
    fs::write(root.join("empty.txt"), "").unwrap();
    replay("files", &root, include_str!("fixtures/files-v2.jsonl"));
}

#[test]
fn files_v2_native_client_backpressure() {
    const MAX_PAGE: usize = 128 << 10;
    const SOCKET_BUFFER: usize = 4 << 10;
    const PADDED_REQUEST: usize = 24 << 10;
    const ROW_BYTES: usize = "00000000한글\r\n".len();

    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut text = String::with_capacity(MAX_PAGE);
    for row in 0..MAX_PAGE / ROW_BYTES {
        writeln!(text, "{row:08}한글\r").unwrap();
    }
    let text = text.as_bytes();
    assert_eq!(text.len(), MAX_PAGE);
    fs::write(root.join("note.txt"), text).unwrap();

    let (mut client, peer) = control();
    for (sender, receiver) in [(&peer, &client), (&client, &peer)] {
        set_socket_send_buffer_size(sender, SOCKET_BUFFER).unwrap();
        set_socket_recv_buffer_size(receiver, SOCKET_BUFFER).unwrap();
        let send = socket_send_buffer_size(sender).unwrap();
        let recv = socket_recv_buffer_size(receiver).unwrap();
        assert!(
            send + recv < PADDED_REQUEST,
            "effective socket buffers are too large: send {send}, receive {recv}"
        );
    }
    let child = start_host_on("files", &root, peer);

    // Close and reap the real host even if a wire assertion fails.
    let result = catch_unwind(AssertUnwindSafe(|| {
        let mut id = 0;
        let accepted = call(&mut client, &mut id, json!({"Connect": "Files"}));
        assert_eq!(accepted["role"], json!("Files"));
        assert_eq!(accepted["max_text"], json!(MAX_PAGE));
        let listing = json!({"Listing": {
            "root": root, "dir": "", "entries": [{"name": "note.txt", "directory": false}],
            "partial": false
        }});
        assert_eq!(
            call(&mut client, &mut id, json!({"Open": {"path": root}})),
            listing
        );

        let preview_header = |client: &mut UnixStream, id: &mut u64| {
            let cursor = *id;
            assert_eq!(
                call(client, id, json!({"Preview": {"path": "note.txt"}})),
                json!({"Preview": {
                    "path": "note.txt", "offset": 0, "total": MAX_PAGE, "cursor": cursor
                }})
            );
            assert_eq!(frame_len(client), MAX_PAGE);
        };

        preview_header(&mut client, &mut id);
        let mut chunk = [0; 257];
        for (index, expected) in text.chunks(chunk.len()).enumerate() {
            let actual = &mut chunk[..expected.len()];
            client.read_exact(actual).unwrap();
            assert_eq!(actual, expected, "preview chunk {index}");
        }

        // Legal JSON whitespace makes this List frame larger than the
        // request-side buffers without depending on a long filesystem path.
        let mut request = json!({"version": 2, "id": id, "body": {"List": {"dir": ""}}})
            .to_string()
            .into_bytes();
        request.resize(PADDED_REQUEST, b' ');
        write_frame(&mut client, &request);
        assert_eq!(read_reply(&mut client, &mut id), listing);

        preview_header(&mut client, &mut id);
        let mut prefix = [0; 26];
        client.read_exact(&mut prefix).unwrap();
        assert_eq!(prefix, text[..prefix.len()]);
        // The remaining body cannot fit in the socket buffers. Closing here
        // forces the host to handle a broken connection while sending it.
    }));
    drop(client);
    let status = wait_after_disconnect(child);
    if let Err(error) = result {
        resume_unwind(error);
    }
    assert_eq!(status.code(), Some(2), "host exited with {status}");
}

#[test]
fn seek_v2_native_client() {
    const MAX_PAGE: usize = 128 << 10;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let line = "한글".repeat(64);
    let mut source = String::with_capacity(2048 * (line.len() + 7) + "끝".len());
    for row in 0..2048 {
        writeln!(source, "{row:04} {line}\r").unwrap();
    }
    source.push('끝'); // The final byte is inside a UTF-8 scalar.
    let source = source.as_bytes();
    let total = source.len();
    fs::write(root.join("note.txt"), source).unwrap();

    let page = |client: &mut UnixStream, id: &mut u64, request| {
        let cursor = *id;
        let header = call(client, id, request);
        let offset = usize::try_from(header["Preview"]["offset"].as_u64().unwrap()).unwrap();
        assert!(offset < total);
        assert_eq!(
            header,
            json!({"Preview": {"path": "note.txt", "offset": offset, "total": total, "cursor": cursor}})
        );
        let raw = read_frame(client, (total - offset).min(MAX_PAGE));
        assert!(!raw.is_empty());
        let end = offset + raw.len();
        assert!(raw == source[offset..end], "wrong page bytes at {offset}");
        assert!(offset == 0 || source[..offset].ends_with(b"\r\n"));
        assert!(end == total || raw.ends_with(b"\r\n"));
        (cursor, offset, end)
    };

    let check = |role, wire_role| {
        let (mut client, child) = start_host(role, &root);
        let mut id = 0;
        let accepted = call(&mut client, &mut id, json!({"Connect": wire_role}));
        assert_eq!(accepted["role"], json!(wire_role));
        let opened = call(&mut client, &mut id, json!({"Open": {"path": root}}));
        assert_eq!(opened["Listing"]["root"], json!(root));
        let (first, offset, first_end) = page(
            &mut client,
            &mut id,
            json!({"Preview": {"path": "note.txt"}}),
        );
        assert_eq!(offset, 0);

        let (tail, tail_offset, end) = page(
            &mut client,
            &mut id,
            json!({"SeekPage": {"cursor": first, "at": total - 1}}),
        );
        assert!(tail_offset > first_end);
        assert_eq!(end, total);

        let (previous, _, previous_end) = page(
            &mut client,
            &mut id,
            json!({"Page": {"cursor": tail, "forward": false}}),
        );
        assert_eq!(previous_end, tail_offset);
        assert_eq!(
            call(
                &mut client,
                &mut id,
                json!({"SeekPage": {"cursor": previous, "at": total}}),
            ),
            json!({"Error": "InvalidPath"})
        );
        if role == "workspace" {
            assert_eq!(
                call(&mut client, &mut id, json!("Sessions")),
                json!({"Sessions": []})
            );
        }
        finish(role, client, child);
    };
    check("files", "Files");
    #[cfg(any(target_os = "linux", feature = "macos-probe"))]
    check("workspace", "Workspace");
}

#[test]
fn review_v2_native_client() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fs::write(root.join("note.txt"), "한글\r\n").unwrap();
    replay_steps(
        "files",
        &root,
        include_str!("fixtures/review-v2.jsonl"),
        Some(&dir),
    );
}

#[test]
fn edit_input_v2_native_client() {
    let fixture = include_str!("fixtures/edit-input-v2.jsonl");
    let check = |role: &str, fixture: &str| {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        fs::write(root.join("note.txt"), "한글\r\n").unwrap();
        replay_steps(role, &root, fixture, Some(&dir));
    };
    check("files", fixture);
    #[cfg(any(target_os = "linux", feature = "macos-probe"))]
    check("workspace", &fixture.replace("\"Files\"", "\"Workspace\""));
}

#[test]
fn file_comparison_v2_native_client() {
    let fixture = include_str!("fixtures/file-comparison-v2.jsonl");
    let check = |role: &str, fixture: &str| {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        fs::write(root.join("note.txt"), "한글\r\n").unwrap();
        replay_steps(role, &root, fixture, Some(&dir));
    };
    check("files", fixture);
    #[cfg(any(target_os = "linux", feature = "macos-probe"))]
    check("workspace", &fixture.replace("\"Files\"", "\"Workspace\""));
}

#[test]
fn branches_v2_native_client() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.join("session.jsonl");
    let source = r#"{"type":"title","v":1}
{"type":"session","version":3,"id":"native-branches"}
{"type":"message","id":"00000001","parentId":null,"message":{"role":"user","content":"질문\r\n"}}
{"type":"message","id":"00000002","parentId":"00000001","message":{"role":"assistant","content":[{"type":"text","text":"한한한/한한\r\n"},{"type":"thinking","text":"한한 CANARY"},{"type":"text","text":"뒤 한한"}]}}
{"type":"message","id":"00000003","parentId":"00000001","message":{"role":"assistant","content":[{"type":"text","text":"온전"}]}}
"#;
    fs::write(&path, source).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    replay("files", &path, include_str!("fixtures/branches-v2.jsonl"));
}

#[test]
fn viewport_v2_native_client() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let path = root.join("session.jsonl");
    let source = r#"{"type":"title","v":1}
{"type":"session","version":3,"id":"native"}
{"type":"message","id":"00000001","parentId":null,"message":{"role":"user","content":"a한"}}
{"type":"message","id":"00000002","parentId":"00000001","message":{"role":"assistant","content":[{"type":"text","text":"답\r\n"}]}}
"#;
    fs::write(&path, source).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    replay("files", &path, include_str!("fixtures/viewport-v2.jsonl"));
}

#[test]
fn recovery_v2_native_client() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let session = "11111111-1111-4111-8111-111111111111";
    let digest = [0u8; 32];
    let header = json!({"state":"OfflineCheckV1", "session":session, "digest":digest});
    let end = json!({"state":"Observed", "session":session, "exit":7});
    let receipt = root.join("offline.check");
    fs::write(&receipt, format!("{header}\n{end}\n")).unwrap();
    fs::set_permissions(receipt, fs::Permissions::from_mode(0o600)).unwrap();
    replay(
        "recovery",
        &root,
        include_str!("fixtures/recovery-v2.jsonl"),
    );
}

#[cfg(any(target_os = "linux", feature = "macos-probe"))]
#[test]
fn engine_v2_native_client_denies_saved_edit_recovery() {
    let engine = if cfg!(target_os = "macos") {
        "/usr/bin/false"
    } else {
        "/bin/false"
    };
    let (mut client, child) = start_host("engine", Path::new(engine));
    let mut id = 0;
    let accepted = call(&mut client, &mut id, json!({"Connect": "Engine"}));
    assert_eq!(accepted["role"], json!("Engine"));
    write_frame(
        &mut client,
        br#"{"version":2,"id":1,"body":{"RecoverEdits":{"path":"/unused/11111111-1111-4111-8111-111111111111.review"}}}"#,
    );
    expect_frame(
        &mut client,
        br#"{"version":2,"id":1,"body":{"Error":"Denied"}}"#,
        "engine refuses saved edits over v2",
    );
    finish("engine", client, child);
}

#[cfg(any(target_os = "linux", feature = "macos-probe"))]
#[test]
fn workspace_v2_native_client_without_hints() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fs::write(root.join("note.txt"), "한글\r\n").unwrap();
    replay(
        "workspace",
        &root,
        include_str!("fixtures/workspace-v2.jsonl"),
    );
}

// A trusted executable that exits before RPC. The session must end Lost,
// never Ready or Closed, while the host's file views stay usable.
#[cfg(any(target_os = "linux", feature = "macos-probe"))]
#[test]
fn workspace_v2_native_client_failed_session_with_hints() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    fs::write(root.join("note.txt"), "한글\r\n").unwrap();
    let engine = if cfg!(target_os = "macos") {
        "/usr/bin/false"
    } else {
        "/bin/false"
    };
    let (mut client, peer) = control();
    let (mut hints, output) = UnixStream::pair().unwrap();
    hints.set_read_timeout(BUDGET).unwrap();
    let child = Command::new(test_host().as_os_str())
        .env_clear()
        .current_dir("/")
        .args(["connect", "workspace", engine])
        .stdin(Stdio::from(OwnedFd::from(peer)))
        .stdout(Stdio::from(OwnedFd::from(output)))
        .spawn()
        .unwrap();
    let mut id = 0;
    let accepted = call(&mut client, &mut id, json!({"Connect": "Workspace"}));
    assert_eq!(
        (&accepted["role"], &accepted["hints"]),
        (&json!("Workspace"), &json!(true))
    );
    let watch = |client: &mut UnixStream, id: &mut u64| {
        let mut reply = call(client, id, json!("WatchSessions"));
        match reply["Sessions"].take() {
            Value::Array(rows) => rows,
            other => panic!("expected sessions, got {other}"),
        }
    };
    assert!(watch(&mut client, &mut id).is_empty());

    let mut opened = call(&mut client, &mut id, json!("OpenSession"));
    let opening = opened["Session"].take();
    assert_eq!(
        (&opening["phase"], &opening["revision"]),
        (&json!("Opening"), &json!(0))
    );
    let session = opening["id"].as_str().unwrap().to_owned();

    // Each wakeup is consumed before re-arming; only the snapshot is state.
    let lost = (0..4)
        .find_map(|_| {
            hint(&mut hints);
            let rows = watch(&mut client, &mut id);
            let [row] = &rows[..] else {
                panic!("one session: {rows:?}")
            };
            assert_eq!(row["id"], json!(session));
            match row["phase"].as_str() {
                Some("Lost") => Some(row.clone()),
                Some("Opening") => None,
                _ => panic!("unconfirmed work reported as {row}"),
            }
        })
        .expect("session never reached Lost");
    assert_eq!(lost["revision"], json!(0));
    assert!(!lost["cause"].is_null(), "{lost}");
    assert_eq!(lost["cleanup_failed"], json!(false));

    let mut terminal = lost.clone();
    terminal["cause"] = Value::Null;
    for stale in [opening, terminal] {
        assert_eq!(
            call(&mut client, &mut id, json!({"AcknowledgeSession": stale})),
            json!({"Error": "Changed"})
        );
    }

    let listing = call(&mut client, &mut id, json!({"Open": {"path": root}}));
    assert_eq!(
        listing["Listing"]["entries"],
        json!([{"name": "note.txt", "directory": false}])
    );
    let preview = call(
        &mut client,
        &mut id,
        json!({"Preview": {"path": "note.txt"}}),
    );
    assert_eq!(preview["Preview"]["total"], json!(8));
    expect_frame(&mut client, "한글\r\n".as_bytes(), "preview text");

    assert_eq!(
        call(&mut client, &mut id, json!({"AcknowledgeSession": lost})),
        json!({"Acknowledged": {"id": session}})
    );
    // The last arm is spent by either the worker's exit or the removal.
    hint(&mut hints);
    assert_eq!(
        call(&mut client, &mut id, json!("Sessions")),
        json!({"Sessions": []})
    );
    finish("workspace", client, child);
}

#[cfg(all(target_os = "macos", feature = "macos-probe"))]
#[test]
fn engine_v2_native_client() {
    replay(
        "engine",
        Path::new("/usr/bin/false"),
        include_str!("fixtures/engine-v2.jsonl"),
    );
}
