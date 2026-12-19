#![cfg(all(target_os = "macos", feature = "macos-local"))]

use cataly_protocol::{
    Connection, ContextSource, Deadline, Fault, HostLaunch, HostRole, ProviderHold, RecordEvidence,
    RecordKind, RecordState, RecoveryRecord, Reply, Request, SpawnedHost, TurnInfo, TurnOutcome,
    TurnPhase, read_session_change, review_digest, trusted_executable,
};
use rustix::event::{PollFd, PollFlags, Timespec, poll};
use serde_json::{Value, json};
use std::fs::{self, Permissions};
use std::io::{ErrorKind, Read, Write};
use std::net::{Ipv4Addr, Shutdown, TcpListener, TcpStream};
use std::os::fd::OwnedFd;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::os::unix::process::ExitStatusExt;
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

#[path = "support/host_path.rs"]
mod host_path;
#[path = "support/macos_wait.rs"]
mod macos_wait;
#[path = "support/openai_loopback.rs"]
mod openai_loopback;
use host_path::{installed_host, test_host};
use macos_wait::{disconnect, wait_for_exit, wait_until};
use openai_loopback::{MODEL, Sse, read_post, remaining};

const GUARD: &str = "/usr/bin/sandbox-exec";
const INERT: &str = "/usr/bin/false";
const COMPLETION_ID: &str = "chatcmpl-synthetic";
const IO_TIMEOUT: Duration = Duration::from_secs(10);
const TURN_TIMEOUT: Duration = Duration::from_secs(60);
const PRIVATE: &str = "test-private-";
const SELECTED: &str = "test-private-selected.rs";
const OMITTED: &str = "test-private-omitted.rs";
const BEFORE: &str = "pub const COUNT: u8 = 1; // test-private-before\n";
const AFTER: &str = "pub const COUNT: u8 = 2; // test-private-after\n";
const OTHER_BEFORE: &str = "pub const OTHER: u8 = 3; // test-private-other-before\n";
const OTHER_AFTER: &str = "pub const OTHER: u8 = 4; // test-private-other-after\n";
const INSTRUCTION: &str = "선택된 변경만 검토하세요. test-private-instruction";

fn private_dir() -> tempfile::TempDir {
    tempfile::Builder::new()
        .prefix(PRIVATE)
        .permissions(Permissions::from_mode(0o700))
        .tempdir()
        .unwrap()
}

fn real_omp() -> PathBuf {
    let engine = PathBuf::from(
        std::env::var_os("CATALY_OMP").expect("set CATALY_OMP to a trusted absolute executable"),
    );
    trusted_executable(&engine).unwrap();
    engine
}

fn call(client: &mut Connection, request: Request) -> Reply {
    client.call(request).expect("Local IPC transport failed")
}

fn loopback_listener() -> TcpListener {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    listener
}

fn no_post(listener: &TcpListener) {
    assert!(
        matches!(listener.accept(), Err(e) if e.kind() == ErrorKind::WouldBlock),
        "unexpected connection to the synthetic endpoint"
    );
}

struct Consent {
    session: String,
    phrase: String,
    bundle: [u8; 32],
}

impl Consent {
    fn decision(&self, input: &str) -> Request {
        Request::DecideTurn {
            session: self.session.clone(),
            input: input.into(),
        }
    }

    fn receipt(&self, revision: Option<u64>, end: End) -> Receipt<'_> {
        Receipt {
            session: &self.session,
            bundle: self.bundle,
            revision,
            end,
        }
    }
}

struct Local {
    host: Option<SpawnedHost>,
    listener: TcpListener,
}

impl Local {
    fn start(engine: &Path, records: &Path) -> Self {
        let mut local = Self {
            host: None,
            listener: loopback_listener(),
        };
        local.launch(engine, records);
        local
    }

    fn launch(&mut self, engine: &Path, records: &Path) {
        assert!(self.host.is_none());
        let port = self.listener.local_addr().unwrap().port().to_string();
        let host = HostLaunch::Local {
            guard: Path::new(GUARD),
            engine,
            port: &port,
            model: MODEL,
            records,
            keep_history: false,
            standby: false,
        }
        .spawn(test_host().as_ref())
        .unwrap();
        let host = self.host.insert(host);
        let caps = host.connection.negotiate().unwrap();
        assert_eq!(caps.role, HostRole::Local);
        assert!(caps.hints && host.hints.is_some());
        assert!(!caps.standby && host.standby.is_none());
        assert!(matches!(
            self.call(Request::WatchTurns),
            Reply::Turns(rows) if rows.is_empty()
        ));
    }

    fn call(&mut self, request: Request) -> Reply {
        call(&mut self.host.as_mut().unwrap().connection, request)
    }

    fn reject(&mut self, request: Request, expected: Fault) {
        let reply = self.call(request);
        assert!(
            matches!(reply, Reply::Error(fault) if fault == expected),
            "{reply:?}"
        );
        no_post(&self.listener);
    }

    fn chat(&mut self, previous: Option<&Consent>, message: &str) -> (String, Consent) {
        let reply = self.call(Request::OfferChat {
            previous: previous.map(|turn| turn.session.clone()),
            message: message.into(),
        });
        let Reply::ChatOffer {
            conversation,
            session,
            phrase,
            destination,
            sha256,
        } = reply
        else {
            panic!("missing chat consent: {reply:?}");
        };
        assert!(phrase.starts_with("CHAT-ONCE "));
        let address = self.listener.local_addr().unwrap();
        assert!(destination.starts_with(&format!("{address} · {MODEL} ·")));
        assert_eq!(sha256, review_digest(message.as_bytes()));
        no_post(&self.listener);
        (
            conversation,
            Consent {
                session,
                phrase,
                bundle: sha256,
            },
        )
    }

    fn review(&mut self, root: &Path) -> (u64, String, Consent) {
        fs::write(root.join(SELECTED), BEFORE).unwrap();
        fs::write(root.join(OMITTED), OTHER_BEFORE).unwrap();
        let path = root.to_str().unwrap().to_owned();
        assert!(matches!(
            self.call(Request::Open { path: path.clone() }),
            Reply::Listing { root, .. } if root == path
        ));
        let reply = self.call(Request::Baseline {
            paths: vec![OMITTED.into(), SELECTED.into()],
        });
        let Reply::Review { baseline, .. } = reply else {
            panic!("missing review baseline: {reply:?}");
        };
        fs::write(root.join(SELECTED), AFTER).unwrap();
        fs::write(root.join(OMITTED), OTHER_AFTER).unwrap();
        let reply = self.call(Request::Compare { baseline });
        let Reply::Review {
            revision, files, ..
        } = reply
        else {
            panic!("missing review comparison: {reply:?}");
        };
        assert_eq!(files.len(), 2);
        assert!(files.iter().all(|file| file.changed == Some(true)));
        let index = files.iter().position(|file| file.path == SELECTED).unwrap() as u32;
        let reply = self.call(Request::PrepareReview {
            revision,
            indices: vec![index],
            instruction: INSTRUCTION.into(),
        });
        let Reply::ReviewBundle {
            revision: prepared,
            bytes,
            sha256,
            text,
        } = reply
        else {
            panic!("missing selected review bundle: {reply:?}");
        };
        assert_eq!(prepared, revision);
        assert_eq!(bytes, text.len() as u64);
        assert_eq!(sha256, review_digest(text.as_bytes()));
        let document: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(document["instruction"], INSTRUCTION);
        let [item] = document["untrusted"].as_array().unwrap().as_slice() else {
            panic!("the bundle must contain only the selected patch");
        };
        assert_eq!(item["index"], index);
        assert_eq!(item["path"], SELECTED);
        let patch = item["patch"].as_str().unwrap();
        assert!(patch.contains(BEFORE.trim_end()) && patch.contains(AFTER.trim_end()));
        for unrelated in [
            OMITTED,
            OTHER_BEFORE.trim_end(),
            OTHER_AFTER.trim_end(),
            &path,
        ] {
            assert!(
                !text.contains(unrelated),
                "unapproved data in review bundle"
            );
        }
        let reply = self.call(Request::OfferTurn { revision, sha256 });
        let Reply::TurnOffer {
            session,
            phrase,
            destination,
            revision: offered,
            sha256: bundle,
        } = reply
        else {
            panic!("missing review consent: {reply:?}");
        };
        assert_eq!(offered, revision);
        assert_eq!(bundle, sha256);
        assert!(phrase.starts_with("LOCAL-ONCE "));
        let address = self.listener.local_addr().unwrap();
        assert!(destination.contains(&format!("{address} · {MODEL}")));
        no_post(&self.listener);
        (
            revision,
            text,
            Consent {
                session,
                phrase,
                bundle,
            },
        )
    }

    fn approve(&mut self, consent: &Consent) {
        no_post(&self.listener);
        let reply = self.call(consent.decision(&consent.phrase));
        assert!(
            matches!(&reply, Reply::Turn(turn) if turn.session == consent.session),
            "{reply:?}"
        );
    }

    /// A new loopback connection or the terminal turn, whichever comes first.
    fn watch(&mut self, consent: &Consent, deadline: Instant) -> Result<TcpStream, TurnInfo> {
        let host = self.host.as_mut().unwrap();
        let hints = host.hints.as_ref().unwrap();
        loop {
            let reply = call(&mut host.connection, Request::WatchTurns);
            let Reply::Turns(turns) = reply else {
                panic!("missing watched turn snapshot: {reply:?}");
            };
            let turn = turns
                .into_iter()
                .find(|turn| turn.session == consent.session)
                .expect("approved turn missing from snapshot");
            if turn.phase == TurnPhase::Finished {
                no_post(&self.listener);
                return Err(turn);
            }

            let mut fds = [
                PollFd::new(&self.listener, PollFlags::IN),
                PollFd::new(hints, PollFlags::IN),
            ];
            let timeout = Timespec::try_from(remaining(deadline)).unwrap();
            assert!(
                poll(&mut fds, Some(&timeout)).unwrap() > 0,
                "turn observation timed out"
            );
            if !fds[1].revents().is_empty() {
                read_session_change(&mut Deadline::new(hints, deadline)).unwrap();
            }
            if !fds[0].revents().is_empty() {
                let (stream, peer) = self.listener.accept().unwrap();
                assert_eq!(peer.ip(), Ipv4Addr::LOCALHOST);
                stream.set_nonblocking(false).unwrap();
                return Ok(stream);
            }
        }
    }

    fn posted<T>(
        &mut self,
        consent: &Consent,
        messages: &[(&str, &str)],
        deadline: Instant,
        inspect_workspace: impl FnOnce(&str) -> T,
    ) -> (TcpStream, u64, T) {
        let mut stream = self
            .watch(consent, deadline)
            .expect("turn finished before an approved POST");
        let io = deadline.min(Instant::now() + IO_TIMEOUT);
        let (bytes, observed) = receive_post(&mut stream, messages, io, inspect_workspace);
        (stream, bytes, observed)
    }

    fn confirmed(
        &mut self,
        consent: &Consent,
        messages: &[(&str, &str)],
        answer: &str,
        sse: Sse,
    ) -> (TurnInfo, Scratch) {
        self.approve(consent);
        let deadline = Instant::now() + TURN_TIMEOUT;
        let (mut stream, posted, scratch) =
            self.posted(consent, messages, deadline, Scratch::validate);
        let io = deadline.min(Instant::now() + IO_TIMEOUT);
        sse.write_to(&mut stream, io);
        assert_closed(&mut stream, io);
        (
            self.completed_answer(consent, posted, answer, &sse, deadline),
            scratch,
        )
    }

    fn completed_answer(
        &mut self,
        consent: &Consent,
        posted: u64,
        answer: &str,
        sse: &Sse,
        deadline: Instant,
    ) -> TurnInfo {
        let turn = self
            .watch(consent, deadline)
            .expect_err("repeated synthetic POST");
        assert_eq!(turn.outcome(), TurnOutcome::ResponseConfirmed, "{turn:?}");
        assert!(!turn.storage_failed && !turn.editable, "{turn:?}");
        assert_eq!(turn.bytes, answer.len() as u64);
        assert!(matches!(
            self.call(Request::ReadTurn { session: turn.session.clone(), version: turn.version, offset: 0 }),
            Reply::Preview { text, offset: 0, total, .. } if text == answer && total == turn.bytes
        ));
        sse.assert_usage(
            self.call(Request::TurnUsage {
                session: turn.session.clone(),
                version: turn.version,
            }),
            posted,
        );
        self.reject(consent.decision(&consent.phrase), Fault::Denied);
        turn
    }

    fn end_chat(&mut self, conversation: &str) {
        assert!(matches!(
            self.call(Request::EndChat {
                conversation: conversation.into(),
            }),
            Reply::ChatClosed { conversation: closed } if closed == conversation
        ));
        no_post(&self.listener);
    }

    fn forget(&mut self, turn: &TurnInfo) {
        assert!(matches!(
            self.call(Request::ForgetTurn {
                session: turn.session.clone(),
                version: turn.version,
            }),
            Reply::Acknowledged { id } if id == turn.session
        ));
    }

    fn await_idle(&mut self, deadline: Instant) {
        // Terminal turn hints can arrive before the conversation owner exits.
        let mut last = None;
        assert!(
            wait_until(deadline, || {
                let reply = self.call(Request::Resources);
                if matches!(
                    reply,
                    Reply::Resources {
                        occupied: 0,
                        conversations: 0,
                        reserved: 0,
                        revoked: false,
                        ..
                    }
                ) {
                    return Some(());
                }
                last = Some(reply);
                None
            })
            .is_some(),
            "Local resources were not released: {last:?}"
        );
        no_post(&self.listener);
    }

    fn crash(&mut self) {
        let host = self.host.as_mut().unwrap();
        // Child is the direct process created by this test. Do not signal its
        // lease owner or any other process; the lifeline must close on its own.
        host.child.kill().unwrap();
        assert_eq!(host.child.wait().unwrap().signal(), Some(libc::SIGKILL));
        drop(self.host.take());
        no_post(&self.listener);
    }

    fn client_eof(&mut self, deadline: Instant) {
        let mut child = disconnect(self.host.take().unwrap());
        let status = wait_for_exit(&mut child, deadline)
            .expect("could not wait for Local host")
            .expect("Local host did not exit after control EOF");
        assert!(status.success(), "Local host exited with {status}");
        no_post(&self.listener);
    }

    fn finish(mut self) {
        self.client_eof(Instant::now() + IO_TIMEOUT);
    }
}

impl Drop for Local {
    fn drop(&mut self) {
        if let Some(host) = self.host.take() {
            // Closing the existing control channel lets the owner clean up.
            let _ = wait_for_exit(&mut disconnect(host), Instant::now() + IO_TIMEOUT);
        }
    }
}

fn receive_post<T>(
    stream: &mut TcpStream,
    expected: &[(&str, &str)],
    deadline: Instant,
    inspect_workspace: impl FnOnce(&str) -> T,
) -> (u64, T) {
    let post = read_post(stream, deadline);
    let body = &post.json;
    assert!(body.get("tools").is_none());
    assert_eq!(
        post.body()
            .windows(PRIVATE.len())
            .filter(|part| *part == PRIVATE.as_bytes())
            .count(),
        expected
            .iter()
            .map(|(_, text)| text.matches(PRIVATE).count())
            .sum::<usize>(),
        "unexpected private fixture data outside the approved messages"
    );
    let messages = body["messages"].as_array().unwrap();
    assert_eq!(messages.len(), expected.len() + 1);
    assert!(messages[0]["role"] == "system", "expected system message");
    let mut workspace = None;
    for (message, (role, approved)) in messages[1..].iter().zip(expected) {
        assert!(message["role"] == *role, "unexpected provider message role");
        let actual = match &message["content"] {
            Value::String(text) => text,
            Value::Array(parts) => {
                match parts.as_slice() {
                    [part] => text_part(part),
                    [reminder, part] if *role == "user" => {
                        let (_, path) = text_part(reminder)
                            .strip_prefix("<system-reminder>\nToday: ")
                            .and_then(|text| text.split_once("; current working directory: '"))
                            .expect("missing OMP workspace reminder");
                        let path = path
                        .strip_suffix("'. Do not repeat this information in your reply.\n</system-reminder>")
                        .expect("invalid OMP workspace reminder");
                        assert!(path == *workspace.get_or_insert(path), "workspace changed");
                        text_part(part)
                    }
                    _ => panic!("unexpected provider message parts"),
                }
            }
            _ => panic!("unexpected provider message content"),
        };
        assert!(
            actual == *approved,
            "provider message differs from approved text"
        );
    }

    (
        post.body().len() as u64,
        inspect_workspace(workspace.expect("missing OMP workspace")),
    )
}

fn text_part(part: &Value) -> &str {
    assert!(part["type"] == "text", "expected a textual part");
    part["text"].as_str().unwrap()
}

fn assert_closed(stream: &mut TcpStream, deadline: Instant) {
    stream.set_read_timeout(Some(remaining(deadline))).unwrap();
    assert_eq!(
        stream.read(&mut [0]).unwrap(),
        0,
        "the loopback connection did not close cleanly"
    );
}

enum End {
    Pending,
    Confirmed,
    NotSent(Fault),
    Unknown(Fault),
}

struct Receipt<'a> {
    session: &'a str,
    bundle: [u8; 32],
    revision: Option<u64>,
    end: End,
}

fn recover(records: &Path, expected: &[Receipt<'_>]) -> Vec<RecoveryRecord> {
    inspect_recovery(records, |reader, rows| {
        assert_receipts(reader, records, rows, expected);
    })
}

fn inspect_recovery(
    records: &Path,
    inspect: impl FnOnce(&mut Connection, &[RecoveryRecord]),
) -> Vec<RecoveryRecord> {
    let mut reader = HostLaunch::Recovery { records }
        .spawn(test_host().as_ref())
        .unwrap();
    let checked = catch_unwind(AssertUnwindSafe(|| {
        let Reply::Recovery(rows) = call(&mut reader.connection, Request::Recovery) else {
            panic!("missing reopened receipt inventory");
        };
        inspect(&mut reader.connection, &rows);
        rows
    }));
    let status = reader.shutdown();
    let rows = checked.unwrap_or_else(|panic| resume_unwind(panic));
    assert!(status.unwrap().success());
    rows
}

fn assert_receipts(
    reader: &mut Connection,
    records: &Path,
    rows: &[RecoveryRecord],
    expected: &[Receipt<'_>],
) {
    assert_eq!(rows.len(), expected.len());
    assert_eq!(fs::read_dir(records).unwrap().count(), expected.len());
    for Receipt {
        session,
        bundle,
        revision,
        end,
    } in expected
    {
        let (state, terminal) = match *end {
            End::Pending => (RecordState::Pending, None),
            End::Confirmed => (RecordState::Confirmed, Some((true, true, None))),
            End::NotSent(cause) => (RecordState::NotSent, Some((false, false, Some(cause)))),
            End::Unknown(cause) => (RecordState::Unknown, Some((true, false, Some(cause)))),
        };
        let row = RecoveryRecord {
            session: (*session).into(),
            kind: RecordKind::Review,
            state,
            archived: false,
        };
        assert!(rows.contains(&row), "missing {row:?} in {rows:?}");
        let reply = call(
            reader,
            Request::RecordDetail {
                session: row.session.clone(),
                kind: RecordKind::Review,
            },
        );
        let Reply::RecordDetail(detail) = reply else {
            panic!("missing reopened receipt evidence");
        };
        assert_eq!(detail.record, row);
        let RecordEvidence::Review {
            revision: recovered_revision,
            bundle: recovered_bundle,
            target,
            missing_from: None,
        } = detail.evidence
        else {
            panic!("wrong receipt evidence");
        };
        assert_eq!(recovered_bundle, *bundle);
        if let Some(revision) = revision {
            assert_eq!(recovered_revision, *revision);
        }
        let path = records.join(format!("{session}.review"));
        let meta = path.symlink_metadata().unwrap();
        assert!(meta.is_file());
        assert_eq!(meta.permissions().mode() & 0o7777, 0o600);
        let raw = fs::read_to_string(path).unwrap();
        assert!(!raw.contains(PRIVATE));
        let mut lines = raw.lines();
        let start: Value = serde_json::from_str(lines.next().unwrap()).unwrap();
        assert!(
            start
                == json!({
                    "session": session, "revision": recovered_revision,
                    "bundle": bundle, "target": target
                }),
            "unexpected receipt start fields"
        );
        if let Some((started, confirmed, cause)) = terminal {
            let end: Value = serde_json::from_str(lines.next().unwrap()).unwrap();
            assert!(
                end == json!({
                    "session": session, "started": started,
                    "cause": cause, "confirmed": confirmed
                }),
                "unexpected terminal receipt fields"
            );
        }
        assert!(lines.next().is_none());
    }
}

#[test]
fn macos_local_denials_leave_no_request_or_receipt() {
    let records = private_dir();
    let records_path = records.path().canonicalize().unwrap();
    let mut local = Local::start(Path::new(INERT), &records_path);
    let (_, first) = local.chat(None, "test-private-superseded");
    let (_, replacement) = local.chat(None, "test-private-replacement");
    local.reject(first.decision(&first.phrase), Fault::Denied);
    local.reject(replacement.decision(&replacement.phrase), Fault::Denied);

    let (_, declined) = local.chat(None, "test-private-declined");
    let Reply::Window { window } = local.call(Request::OpenWindow) else {
        panic!("missing independent window");
    };
    local.reject(
        Request::InWindow {
            window,
            request: Box::new(declined.decision(&declined.phrase)),
        },
        Fault::Denied,
    );
    local.reject(declined.decision(""), Fault::Denied);
    local.reject(declined.decision(&declined.phrase), Fault::Denied);

    let project = private_dir();
    let root = project.path().canonicalize().unwrap();
    let (_, _, changed) = local.review(&root);
    const NEWER: &str = "pub const COUNT: u8 = 5; // test-private-after-offer\n";
    fs::write(root.join(SELECTED), NEWER).unwrap();
    local.reject(changed.decision(&changed.phrase), Fault::Changed);
    local.finish();
    assert_eq!(fs::read_to_string(root.join(SELECTED)).unwrap(), NEWER);
    assert_eq!(fs::read_to_string(root.join(OMITTED)).unwrap(), OTHER_AFTER);
    recover(&records_path, &[]);
}

#[test]
fn macos_local_failed_start_recovers_as_not_sent() {
    let records = private_dir();
    let path = records.path().canonicalize().unwrap();
    let mut local = Local::start(Path::new(INERT), &path);
    let failed = [
        "test-private-failed-start-first",
        "test-private-failed-start-second",
        "test-private-failed-start-third",
    ]
    .map(|message| {
        let (_, consent) = local.chat(None, message);
        local.approve(&consent);
        let turn = local
            .watch(&consent, Instant::now() + TURN_TIMEOUT)
            .expect_err("a failed launch must not connect to loopback");
        assert_eq!(turn.outcome(), TurnOutcome::NotSent, "{turn:?}");
        assert!(!turn.storage_failed, "{turn:?}");
        assert!(matches!(
            local.call(Request::TurnUsage {
                session: turn.session.clone(),
                version: turn.version,
            }),
            Reply::TurnUsage {
                attempted_body_bytes: None,
                tokens: None,
                ..
            }
        ));
        local.reject(consent.decision(&consent.phrase), Fault::Denied);
        local.forget(&turn);
        local.await_idle(Instant::now() + IO_TIMEOUT);
        (consent, turn.cause.unwrap())
    });
    local.finish();
    recover(
        &path,
        &failed
            .each_ref()
            .map(|(consent, cause)| consent.receipt(None, End::NotSent(*cause))),
    );
}

#[test]
#[ignore = "requires a trusted native OMP executable via CATALY_OMP"]
fn macos_local_live_omp() {
    const FIRST: &str = "첫 질문입니다. test-private-first";
    const FIRST_ANSWER: &str = "첫 응답입니다. test-private-first-answer";
    const NEXT: &str = "이어서 답해 주세요. test-private-next";
    const NEXT_ANSWER: &str = "두 번째 응답입니다. test-private-next-answer";
    const REVIEW_ANSWER: &str = "선택한 변경만 확인했습니다. test-private-review-answer";

    let engine = real_omp();
    let records = private_dir();
    let records_path = records.path().canonicalize().unwrap();
    let mut local = Local::start(&engine, &records_path);

    let (conversation, first) = local.chat(None, FIRST);
    let (first_turn, first_scratch) = local.confirmed(
        &first,
        &[("user", FIRST)],
        FIRST_ANSWER,
        Sse::chat(COMPLETION_ID, FIRST_ANSWER),
    );
    let (same, next) = local.chat(Some(&first), NEXT);
    assert_eq!(same, conversation);
    assert_ne!(next.session, first.session);
    let (next_turn, next_scratch) = local.confirmed(
        &next,
        &[("user", FIRST), ("assistant", FIRST_ANSWER), ("user", NEXT)],
        NEXT_ANSWER,
        Sse::chunked_chat(COMPLETION_ID, NEXT_ANSWER),
    );
    assert!(
        first_scratch.home == next_scratch.home && first_scratch.identity == next_scratch.identity,
        "continuation did not use the live chat worker"
    );
    local.forget(&first_turn);
    local.forget(&next_turn);
    local.end_chat(&conversation);
    let cleanup = Instant::now() + IO_TIMEOUT;
    local.await_idle(cleanup);
    next_scratch.await_removal(cleanup);

    let project = private_dir();
    let root = project.path().canonicalize().unwrap();
    let (revision, bundle, review) = local.review(&root);
    // Unsupported actions must not use or replace the pending review authority.
    for request in [
        Request::OfferDraft {
            message: FIRST.into(),
        },
        Request::OfferCheck {
            tool: INERT.into(),
            paths: vec![SELECTED.into()],
            args: vec![],
        },
        Request::OfferApply {
            session: first.session.clone(),
            sha256: first.bundle,
            indices: vec![0],
        },
        Request::OfferSavedChat {
            message: FIRST.into(),
        },
        Request::PrepareResume {
            session: first.session.clone(),
            message: NEXT.into(),
        },
        Request::PrepareContext {
            source: ContextSource::Delegate {
                session: first.session.clone(),
                version: first_turn.version,
            },
            instruction: INSTRUCTION.into(),
        },
        Request::DetachTurns {
            sessions: vec![first.session.clone()],
        },
        Request::ResumeTurns,
    ] {
        local.reject(request, Fault::Unsupported);
    }
    local.confirmed(
        &review,
        &[("user", &bundle)],
        REVIEW_ANSWER,
        Sse::chat(COMPLETION_ID, REVIEW_ANSWER),
    );
    local.finish();

    assert_eq!(fs::read_dir(&root).unwrap().count(), 2);
    assert_eq!(fs::read_to_string(root.join(SELECTED)).unwrap(), AFTER);
    assert_eq!(fs::read_to_string(root.join(OMITTED)).unwrap(), OTHER_AFTER);
    recover(
        &records_path,
        &[
            first.receipt(None, End::Confirmed),
            next.receipt(None, End::Confirmed),
            review.receipt(Some(revision), End::Confirmed),
        ],
    );
}

#[test]
#[ignore = "requires a trusted native OMP executable via CATALY_OMP"]
fn macos_local_controller_loss_does_not_replay() {
    exercise_controller_loss(ControllerLoss::Sigkill);
}

#[test]
#[ignore = "requires a trusted native OMP executable via CATALY_OMP"]
fn macos_local_client_eof_does_not_replay() {
    exercise_controller_loss(ControllerLoss::Eof);
}

enum ControllerLoss {
    Sigkill,
    Eof,
}

fn exercise_controller_loss(loss: ControllerLoss) {
    const MESSAGE: &str = "test-private-controller-loss";
    let engine = real_omp();
    let records = private_dir();
    let path = records.path().canonicalize().unwrap();
    let mut local = Local::start(&engine, &path);

    let (_, interrupted) = local.chat(None, MESSAGE);
    local.approve(&interrupted);
    let (mut upstream, _, scratch) = local.posted(
        &interrupted,
        &[("user", MESSAGE)],
        Instant::now() + TURN_TIMEOUT,
        Scratch::validate,
    );
    // The complete POST arrived; no SSE bytes have been sent back.
    let deadline = Instant::now() + IO_TIMEOUT;
    let end = match loss {
        ControllerLoss::Sigkill => {
            local.crash();
            End::Pending
        }
        ControllerLoss::Eof => {
            local.client_eof(deadline);
            End::Unknown(Fault::Unavailable)
        }
    };
    assert_closed(&mut upstream, deadline);
    scratch.await_removal(deadline);

    let receipt = path.join(format!("{}.review", interrupted.session));
    let saved = fs::read(&receipt).unwrap();
    let evidence = recover(&path, &[interrupted.receipt(None, end)]);
    assert!(evidence[0].state.unresolved());

    // Keep the same listener and records directory so an automatic resend
    // or a new authorization would have to cross the same observed boundary.
    local.launch(&engine, &path);
    let port = local.listener.local_addr().unwrap().port();
    assert!(matches!(
        local.call(Request::ProviderStatus),
        Reply::ProviderStatus { port: actual, hold: Some(ProviderHold::Unresolved), .. }
            if actual == port
    ));
    assert!(matches!(
        local.call(Request::Recovery),
        Reply::Recovery(rows) if rows == evidence
    ));
    assert!(matches!(
        local.call(Request::PendingRecords),
        Reply::PendingRecords { sessions } if sessions == [interrupted.session.clone()]
    ));
    local.reject(interrupted.decision(&interrupted.phrase), Fault::Busy);
    local.reject(
        Request::OfferChat {
            previous: Some(interrupted.session.clone()),
            message: "test-private-lost-continuation".into(),
        },
        Fault::UnknownSession,
    );
    let (_, fresh) = local.chat(None, "test-private-new-consent-after-loss");
    local.reject(fresh.decision(&fresh.phrase), Fault::Busy);
    assert!(matches!(
        local.call(Request::WatchTurns),
        Reply::Turns(rows) if rows.is_empty()
    ));
    local.finish();
    assert_eq!(fs::read(receipt).unwrap(), saved);
    assert_eq!(fs::read_dir(&path).unwrap().count(), 1);
}

#[test]
#[ignore = "requires a trusted native OMP executable via CATALY_OMP"]
fn macos_local_cancel_is_scoped() {
    const CONTINUE: &str = "test-private-cancel-independent";
    const STOP: &str = "test-private-cancel-target";
    const ANSWER: &str = "독립 응답입니다. test-private-independent-answer";
    let engine = real_omp();
    let records = private_dir();
    let path = records.path().canonicalize().unwrap();
    let mut local = Local::start(&engine, &path);
    let deadline = Instant::now() + TURN_TIMEOUT;

    // Establish both in-flight POSTs before releasing either response.
    // Accept one at a time so arrival order is not inferred from IPC order.
    let (conversation, keep) = local.chat(None, CONTINUE);
    local.approve(&keep);
    let (mut kept_stream, kept_bytes, kept_scratch) =
        local.posted(&keep, &[("user", CONTINUE)], deadline, Scratch::validate);
    let (_, stop) = local.chat(None, STOP);
    local.approve(&stop);
    let (mut stopped_stream, stopped_bytes, stopped_scratch) =
        local.posted(&stop, &[("user", STOP)], deadline, Scratch::validate);
    assert_ne!(kept_scratch.home, stopped_scratch.home);
    let Reply::Turns(in_flight) = local.call(Request::WatchTurns) else {
        panic!("missing concurrent turn snapshot");
    };
    for consent in [&keep, &stop] {
        assert!(in_flight.iter().any(|turn| {
            turn.session == consent.session
                && turn.started
                && turn.bytes == 0
                && turn.outcome() == TurnOutcome::Pending
        }));
    }

    let requested = local.call(Request::StopTurn {
        session: stop.session.clone(),
    });
    assert!(
        matches!(&requested, Reply::Turn(turn)
            if turn.session == stop.session && turn.started
                && matches!(turn.phase, TurnPhase::Stopping | TurnPhase::Finished)),
        "{requested:?}"
    );
    let io = deadline.min(Instant::now() + IO_TIMEOUT);
    let kept_answer = Sse::chat(COMPLETION_ID, ANSWER);
    kept_answer.write_to(&mut kept_stream, io);
    assert_closed(&mut stopped_stream, io);
    assert_closed(&mut kept_stream, io);
    let stopped = local
        .watch(&stop, deadline)
        .expect_err("a cancelled turn must not send a second POST");
    assert_eq!(stopped.outcome(), TurnOutcome::Unknown, "{stopped:?}");
    assert_eq!(stopped.bytes, 0);
    assert!(!stopped.storage_failed, "{stopped:?}");
    let cause = stopped.cause.expect("missing terminal cause after stop");
    assert!(
        !matches!(cause, Fault::Deadline | Fault::Cleanup),
        "{stopped:?}"
    );
    assert!(matches!(
        local.call(Request::TurnUsage {
            session: stop.session.clone(),
            version: stopped.version,
        }),
        Reply::TurnUsage { attempted_body_bytes: Some(bytes), .. } if bytes == stopped_bytes
    ));
    local.reject(stop.decision(&stop.phrase), Fault::Denied);
    local.completed_answer(&keep, kept_bytes, ANSWER, &kept_answer, deadline);

    // Cancellation closes its own conversation; the other still needs an
    // explicit close. Observe both validated homes, without touching them.
    local.end_chat(&conversation);
    let cleanup = Instant::now() + IO_TIMEOUT;
    stopped_scratch.await_removal(cleanup);
    kept_scratch.await_removal(cleanup);
    local.finish();
    recover(
        &path,
        &[
            stop.receipt(None, End::Unknown(cause)),
            keep.receipt(None, End::Confirmed),
        ],
    );
}

// Only the readiness/continue byte leaves the driver; the terminal text and
// its one-shot phrase stay in the PTY. Closing the control socket aborts a
// driver waiting for either terminal output or permission to type.
const TERMINAL_DRIVER: &str = r#"
import os, pty, re, select, subprocess, sys, termios, time

limit, question, answer, destination, *command = sys.argv[1:]
question, answer, destination = (text.encode("utf-8") for text in (question, answer, destination))
deadline = time.monotonic() + float(limit)
prompt = b"Question (Enter to end): "
master, slave = pty.openpty()
client = None
stage = "launch"

def remaining():
    return max(0, deadline - time.monotonic())

def readable(*fds):
    ready, _, _ = select.select(fds, [], [], remaining())
    if not ready:
        raise TimeoutError
    return ready

screen = bytearray()

def expect(pattern):
    while remaining():
        match = re.search(pattern, screen)
        if match:
            captured = match.group(1) if match.lastindex else None
            del screen[:match.end()]
            return captured
        if 0 in readable(0, master):
            raise RuntimeError
        data = os.read(master, 4096)
        if not data or len(screen) + len(data) > 16384:
            raise RuntimeError
        screen.extend(data)
    raise TimeoutError

def type_line(text):
    if os.write(master, text + b"\n") != len(text) + 1:
        raise RuntimeError

try:
    settings = termios.tcgetattr(slave)
    settings[3] &= ~termios.ECHO
    termios.tcsetattr(slave, termios.TCSANOW, settings)
    client = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave, env={})
    os.close(slave)
    slave = None
    stage = "question prompt"
    expect(re.escape(prompt))
    type_line(question)
    stage = "approval prompt"
    expect(re.escape(b'Question: "' + question + b'"\r\n'))
    expect(re.escape(b'Destination: "' + destination))
    phrase = expect(rb"Type (CHAT-ONCE [0-9a-f]{8}) to send once, or Enter to decline\.\r\n> ")
    os.write(1, b"+")
    readable(0)
    if os.read(0, 1) != b"+":
        raise RuntimeError
    type_line(phrase)
    stage = "confirmed answer"
    expect(re.escape(b'Answer: "' + answer + b'"\r\n'))
    expect(re.escape(prompt))
    type_line(b"")
    stage = "clean client exit"
    if client.wait(timeout=remaining()) != 0:
        raise RuntimeError
except (OSError, RuntimeError, subprocess.TimeoutExpired):
    sys.exit("packaged terminal failed at " + stage)
finally:
    os.close(master)
    if slave is not None:
        os.close(slave)
    if client is not None and client.poll() is None:
        client.kill()
        client.wait()
"#;

struct TerminalDriver {
    child: Child,
    control: UnixStream,
}

impl Drop for TerminalDriver {
    fn drop(&mut self) {
        let _ = self.control.shutdown(Shutdown::Both);
        let _ = self.child.wait();
    }
}

#[test]
#[ignore = "requires an installed backend, Python 3 and trusted native OMP via CATALY_OMP"]
fn macos_packaged_terminal_approves_once() {
    const QUESTION: &str = "설치한 터미널의 질문입니다. test-private-terminal-question";
    const ANSWER: &str = "설치한 터미널의 응답입니다. test-private-terminal-answer";

    let host = installed_host().expect("set CATALY_TEST_MACOS_HOST to the installed host");
    let client = host.with_file_name("local_chat");
    trusted_executable(&client).expect("missing or untrusted installed local_chat");
    let engine = real_omp();
    let records = private_dir();
    let path = records.path().canonicalize().unwrap();
    let listener = loopback_listener();
    let address = listener.local_addr().unwrap();
    let (control, driver) = UnixStream::pair().unwrap();
    let deadline = Instant::now() + TURN_TIMEOUT;
    let child = Command::new("python3")
        .args(["-I", "-S", "-c", TERMINAL_DRIVER])
        .args([
            TURN_TIMEOUT.as_secs().to_string(),
            QUESTION.into(),
            ANSWER.into(),
            format!("{address} · {MODEL} ·"),
        ])
        .arg(client)
        .arg(host)
        .arg(GUARD)
        .arg(engine)
        .arg(address.port().to_string())
        .arg(MODEL)
        .arg(&path)
        .stdin(Stdio::from(OwnedFd::from(driver.try_clone().unwrap())))
        .stdout(Stdio::from(OwnedFd::from(driver)))
        .spawn()
        .expect("could not start the Python 3 PTY driver");
    let mut terminal = TerminalDriver { child, control };

    terminal
        .control
        .set_read_timeout(Some(remaining(deadline)))
        .unwrap();
    let mut ready = [0];
    terminal
        .control
        .read_exact(&mut ready)
        .expect("terminal did not reach approval");
    assert_eq!(ready, *b"+");
    no_post(&listener);
    terminal
        .control
        .set_write_timeout(Some(remaining(deadline)))
        .unwrap();
    terminal.control.write_all(b"+").unwrap();

    let mut fds = [
        PollFd::new(&listener, PollFlags::IN),
        PollFd::new(&terminal.control, PollFlags::IN),
    ];
    let timeout = Timespec::try_from(remaining(deadline)).unwrap();
    assert!(
        poll(&mut fds, Some(&timeout)).unwrap() > 0,
        "no terminal POST"
    );
    assert!(
        fds[1].revents().is_empty(),
        "terminal stopped before its POST"
    );
    let (mut stream, peer) = listener.accept().unwrap();
    assert_eq!(peer.ip(), Ipv4Addr::LOCALHOST);
    stream.set_nonblocking(false).unwrap();
    let io = deadline.min(Instant::now() + IO_TIMEOUT);
    let (_, scratch) = receive_post(&mut stream, &[("user", QUESTION)], io, Scratch::validate);
    Sse::chat(COMPLETION_ID, ANSWER).write_to(&mut stream, io);
    assert_closed(&mut stream, io);
    assert!(
        terminal.child.wait().unwrap().success(),
        "terminal did not complete"
    );
    no_post(&listener);
    scratch.await_removal(Instant::now() + IO_TIMEOUT);

    inspect_recovery(&path, |reader, rows| {
        let [row] = rows else {
            panic!("the terminal must leave exactly one receipt");
        };
        assert_receipts(
            reader,
            &path,
            rows,
            &[Receipt {
                session: &row.session,
                bundle: review_digest(QUESTION.as_bytes()),
                revision: None,
                end: End::Confirmed,
            }],
        );
    });
}

struct Scratch {
    home: PathBuf,
    identity: (u64, u64),
}

impl Scratch {
    fn validate(workspace: &str) -> Self {
        // The relay has already bound this reminder to the running OMP
        // workspace. Independently restrict observation to one local name.
        let home = Path::new(workspace).parent().unwrap();
        let label = home.file_name().and_then(|part| part.to_str()).unwrap();
        let suffix = label.strip_prefix("cataly-probe-").unwrap();
        assert!(!suffix.is_empty() && suffix.bytes().all(|byte| byte.is_ascii_alphanumeric()));
        // OMP may spell the system temporary directory as /tmp. Compare
        // text exactly, then observe only the independently constructed path.
        let spelling = workspace.strip_prefix("/private").unwrap_or(workspace);
        assert!(
            spelling == format!("/tmp/{label}/workspace"),
            "unexpected OMP workspace location"
        );
        let home = Path::new("/private/tmp").join(label);
        let metadata = home.symlink_metadata().unwrap();
        assert!(metadata.is_dir());
        assert_eq!(metadata.uid(), rustix::process::geteuid().as_raw());
        assert_eq!(metadata.permissions().mode() & 0o7777, 0o700);
        Self {
            home,
            identity: (metadata.dev(), metadata.ino()),
        }
    }

    fn await_removal(self, deadline: Instant) {
        // Observe only this validated directory. Never enumerate scratch
        // homes, infer ownership from a PID, or remove anything here.
        assert!(
            wait_until(deadline, || match self.home.symlink_metadata() {
                Err(error) if error.kind() == ErrorKind::NotFound => Some(()),
                Err(error) => panic!("could not observe scratch cleanup: {error}"),
                Ok(metadata) => {
                    assert_eq!((metadata.dev(), metadata.ino()), self.identity);
                    None
                }
            })
            .is_some(),
            "private scratch was not removed"
        );
    }
}
