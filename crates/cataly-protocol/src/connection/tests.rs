use super::*;

fn frame(id: u64, body: impl Serialize) -> Vec<u8> {
    let mut bytes = Vec::new();
    send(&mut bytes, id, body, OPENING_LIMIT).unwrap();
    bytes
}

#[test]
fn rejects_invalid_discovery_and_closes() {
    let files = Capabilities::new(HostRole::Files, false, false).unwrap();
    let workspace = Capabilities::new(HostRole::Workspace, false, false).unwrap();
    let elevated = frame(0, workspace);
    let mut old = frame(0, files);
    assert_eq!(&old[4..16], br#"{"version":2"#);
    old[15] = b'1';
    let mut future = old.clone();
    future[15] = b'3';
    let oversized = u32::MAX.to_be_bytes();

    for half_closed in [true, false] {
        for response in [&elevated[..], &old, &future, &oversized] {
            let (socket, mut peer) = UnixStream::pair().unwrap();
            let duplicate = socket.try_clone().unwrap();
            peer.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            peer.write_all(response).unwrap();
            if half_closed {
                peer.shutdown(Shutdown::Write).unwrap();
            }
            let mut conn = Connection::new(socket, HostRole::Files, Duration::from_secs(2));

            let error = conn.call(Request::Check).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidData);
            assert_eq!(
                conn.call(Request::Check).unwrap_err().kind(),
                io::ErrorKind::NotConnected,
            );

            // Neither the failed object nor a duplicate can keep the peer
            // waiting for another request.
            assert!(matches!(
                recv::<Opening>(&mut peer, 0, OPENING_LIMIT).unwrap(),
                Opening::Connect(HostRole::Files)
            ));
            assert_eq!(peer.read(&mut [0]).unwrap(), 0);
            drop((conn, duplicate));
        }
    }
}

#[cfg(target_os = "macos")]
#[test]
fn unavailable_roles_do_not_exchange_openings() {
    let budget = Duration::from_secs(2);
    let rejects_opening = |role| {
        let mut opening = io::Cursor::new(frame(0, Opening::Connect(role)));
        assert_eq!(
            accept(&mut opening, role, true, false).unwrap_err().kind(),
            ErrorKind::Unsupported
        );
        assert_eq!(opening.position(), 0);

        let (socket, mut peer) = UnixStream::pair().unwrap();
        peer.set_read_timeout(Some(budget)).unwrap();
        let mut conn = Connection::new(socket, role, budget);
        assert_eq!(
            conn.call(Request::Check).unwrap_err().kind(),
            ErrorKind::Unsupported
        );
        assert_eq!(peer.read(&mut [0]).unwrap(), 0);
        assert_eq!(
            conn.negotiate().unwrap_err().kind(),
            ErrorKind::NotConnected
        );
    };
    #[cfg(not(feature = "macos-local"))]
    rejects_opening(HostRole::Local);
    rejects_opening(HostRole::LocalHistory);
}

#[cfg(target_os = "macos")]
#[test]
fn macos_refuses_resume_without_writing() {
    let (socket, mut peer) = UnixStream::pair().unwrap();
    let budget = Duration::from_secs(2);
    peer.set_read_timeout(Some(budget)).unwrap();
    assert!(matches!(
        Connection::resume(socket, budget), Err(e) if e.kind() == ErrorKind::Unsupported
    ));
    assert_eq!(peer.read(&mut [0]).unwrap(), 0);
}

#[cfg(all(target_os = "macos", feature = "macos-local"))]
#[test]
fn macos_local_refuses_standby_before_reading_an_opening() {
    let role = HostRole::Local;
    let mut opening = io::Cursor::new(frame(0, Opening::Connect(role)));
    assert_eq!(
        accept(&mut opening, role, true, true).unwrap_err().kind(),
        ErrorKind::Unsupported
    );
    assert_eq!(opening.position(), 0);
}

#[cfg(all(target_os = "macos", feature = "macos-local"))]
#[test]
fn macos_local_rejects_invalid_channel_capabilities() {
    let role = HostRole::Local;
    let valid = Capabilities::new(role, true, false).unwrap();
    let budget = Duration::from_secs(2);
    for (hints, standby) in [(false, false), (true, true)] {
        let (socket, mut peer) = UnixStream::pair().unwrap();
        peer.set_read_timeout(Some(budget)).unwrap();
        let caps = Capabilities {
            hints,
            standby,
            ..valid
        };
        send(&mut peer, 0, caps, OPENING_LIMIT).unwrap();
        let mut conn = Connection::new(socket, role, budget);
        assert_eq!(
            conn.call(Request::Check).unwrap_err().kind(),
            ErrorKind::InvalidData
        );
        assert!(matches!(
            recv::<Opening>(&mut peer, 0, OPENING_LIMIT).unwrap(),
            Opening::Connect(HostRole::Local)
        ));
        assert_eq!(peer.read(&mut [0]).unwrap(), 0);
    }
}

#[cfg(target_os = "linux")]
#[test]
fn lost_inherited_channels_stop_the_first_business_request() {
    for role in [HostRole::Workspace, HostRole::Local] {
        let (socket, mut peer) = UnixStream::pair().unwrap();
        let local = role == HostRole::Local;
        let caps = Capabilities::new(role, local, false).unwrap();
        send(&mut peer, 0, caps, OPENING_LIMIT).unwrap();
        let mut conn =
            Connection::new(socket, role, Duration::from_secs(2)).with_channels(true, local);
        assert_eq!(
            conn.call(Request::Open {
                path: "/private".into()
            })
            .unwrap_err()
            .kind(),
            ErrorKind::InvalidData
        );
        let _: Opening = recv(&mut peer, 0, OPENING_LIMIT).unwrap();
        assert_eq!(peer.read(&mut [0]).unwrap(), 0);
    }
}

const CHECK_1: &[u8] = b"\0\0\0\x23{\"version\":2,\"id\":1,\"body\":\"Check\"}";

/// A files host that has queued its discovery reply and stays open.
fn files_peer_within(budget: Duration) -> (Connection, UnixStream, UnixStream) {
    let (socket, mut peer) = UnixStream::pair().unwrap();
    let files = Capabilities::new(HostRole::Files, false, false).unwrap();
    send(&mut peer, 0, files, OPENING_LIMIT).unwrap();
    let local = socket.try_clone().unwrap();
    (
        Connection::new(socket, HostRole::Files, budget),
        local,
        peer,
    )
}

fn files_peer(replies: &[&[u8]]) -> (Connection, UnixStream) {
    let (conn, _, mut peer) = files_peer_within(Duration::from_secs(2));
    for reply in replies {
        peer.write_all(reply).unwrap();
    }
    peer.shutdown(Shutdown::Write).unwrap();
    (conn, peer)
}

/// The opening, then every business byte the connection wrote until it closed.
fn written(conn: Connection, mut peer: UnixStream) -> Vec<u8> {
    drop(conn);
    assert!(matches!(
        recv::<Opening>(&mut peer, 0, OPENING_LIMIT).unwrap(),
        Opening::Connect(HostRole::Files)
    ));
    let mut requests = Vec::new();
    peer.read_to_end(&mut requests).unwrap();
    requests
}

fn oversized() -> Request {
    Request::Open {
        path: "x".repeat(crate::MAX_REQUEST),
    }
}

#[test]
fn oversized_requests_write_nothing_and_keep_the_next_id() {
    const CHECK_2: &[u8] = b"\0\0\0\x23{\"version\":2,\"id\":2,\"body\":\"Check\"}";
    let (mut conn, peer) = files_peer(&[&frame(1, Reply::Checked), &frame(2, Reply::Checked)]);

    // First request: discovery runs, the business frame does not.
    assert!(matches!(
        conn.call(oversized()),
        Ok(Reply::Error(Fault::TooLarge))
    ));
    assert!(matches!(conn.call(Request::Check), Ok(Reply::Checked)));
    // After a baseline exchange: nested in a window, and only a sixth of the
    // limit until JSON escaping inflates each control character sixfold.
    let raw = crate::MAX_REQUEST / 6 + 1;
    let escaped = Request::InWindow {
        window: 1,
        request: Box::new(Request::Open {
            path: "\u{1}".repeat(raw),
        }),
    };
    assert!(matches!(
        conn.call(escaped),
        Ok(Reply::Error(Fault::TooLarge))
    ));
    assert!(matches!(conn.call(Request::Check), Ok(Reply::Checked)));

    assert_eq!(written(conn, peer), [CHECK_1, CHECK_2].concat());
}

#[test]
fn the_limit_counts_escaped_frame_bytes_exactly() {
    let open = |plain: usize, quotes: usize| Request::Open {
        path: "x".repeat(plain) + &"\"".repeat(quotes),
    };
    let overhead = crate::encode(1, open(0, 0), usize::MAX)
        .unwrap()
        .unwrap()
        .len()
        - 4;
    let room = crate::MAX_REQUEST - overhead;
    let (plain, quotes) = (room % 2, room / 2);
    let fits = open(plain, quotes);
    let legacy = [
        &(crate::MAX_REQUEST as u32).to_be_bytes()[..],
        &serde_json::to_vec(&crate::Frame {
            version: 2,
            id: 1,
            body: &fits,
        })
        .unwrap(),
    ]
    .concat();

    // The direct call leaves its explicit ID unused and the stream untouched.
    let mut direct = io::Cursor::new(Vec::new());
    assert_eq!(
        crate::call(&mut direct, 1, open(plain, quotes + 1))
            .unwrap_err()
            .kind(),
        ErrorKind::InvalidInput
    );
    assert!(direct.get_ref().is_empty());

    // A full-size frame can exceed a default socket buffer (macOS), so the
    // peer drains concurrently, bounded by size and a read timeout.
    let (mut conn, mut peer) = files_peer(&[&frame(1, Reply::Error(Fault::Denied))]);
    peer.set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    let received = std::thread::scope(|scope| {
        let reader = scope.spawn(|| {
            assert!(matches!(
                recv::<Opening>(&mut peer, 0, OPENING_LIMIT).unwrap(),
                Opening::Connect(HostRole::Files)
            ));
            let mut requests = Vec::new();
            (&mut peer)
                .take(legacy.len() as u64 + 1)
                .read_to_end(&mut requests)
                .unwrap();
            requests
        });
        assert!(matches!(
            conn.call(open(plain, quotes + 1)),
            Ok(Reply::Error(Fault::TooLarge))
        ));
        assert!(matches!(conn.call(fits), Ok(Reply::Error(Fault::Denied))));
        drop(conn);
        reader.join().unwrap()
    });
    assert_eq!(received, legacy);
}

#[test]
fn reply_errors_after_a_local_too_large_stay_terminal() {
    let checked = frame(1, Reply::Checked);
    let truncated = &checked[..checked.len() - 1];
    let foreign = frame(2, Reply::Checked);
    let oversized_reply = u32::MAX.to_be_bytes();
    let malformed = b"\0\0\0\x02{}";

    for reply in [truncated, &foreign, &oversized_reply, malformed] {
        let (mut conn, peer) = files_peer(&[reply]);
        assert!(matches!(
            conn.call(oversized()),
            Ok(Reply::Error(Fault::TooLarge))
        ));
        assert_eq!(
            conn.call(Request::Check).unwrap_err().kind(),
            ErrorKind::InvalidData
        );
        // A closed stream never answers locally, oversized or not.
        for request in [oversized(), Request::Check] {
            assert_eq!(
                conn.call(request).unwrap_err().kind(),
                ErrorKind::NotConnected
            );
        }
        assert_eq!(written(conn, peer), CHECK_1);
    }
}

fn not_written(result: Result<Reply, CallError>) -> ErrorKind {
    match result {
        Err(CallError::NotWritten(error)) => error.kind(),
        other => panic!("expected NotWritten, got {other:?}"),
    }
}

fn unconfirmed(result: Result<Reply, CallError>) -> ErrorKind {
    match result {
        Err(CallError::Unconfirmed(error)) => error.kind(),
        other => panic!("expected Unconfirmed, got {other:?}"),
    }
}

#[test]
fn typed_local_too_large_keeps_ids_and_host_faults_stay_replies() {
    let (mut conn, peer) = files_peer(&[
        &frame(1, Reply::Error(Fault::TooLarge)),
        &frame(2, Reply::Error(Fault::Denied)),
    ]);
    // Discovery runs first; the oversized frame and its ID never leave.
    assert!(matches!(
        conn.call_with_evidence(oversized()),
        Err(CallError::TooLarge)
    ));
    // The host's own TooLarge is an ordinary reply to request 1.
    assert!(matches!(
        conn.call_with_evidence(Request::Check),
        Ok(Reply::Error(Fault::TooLarge))
    ));
    assert!(matches!(
        conn.call_with_evidence(oversized()),
        Err(CallError::TooLarge)
    ));
    assert!(matches!(
        conn.call_with_evidence(Request::Check),
        Ok(Reply::Error(Fault::Denied))
    ));
    // Request 3 is written, then the host closes without a reply.
    assert_eq!(
        unconfirmed(conn.call_with_evidence(Request::Check)),
        ErrorKind::UnexpectedEof
    );
    assert_eq!(
        not_written(conn.call_with_evidence(oversized())),
        ErrorKind::NotConnected
    );
    let checks = [1, 2, 3].map(|id| frame(id, Request::Check)).concat();
    assert_eq!(written(conn, peer), checks);
}

#[test]
fn failed_openings_and_spent_budgets_write_no_request() {
    let (socket, mut peer) = UnixStream::pair().unwrap();
    let elevated = Capabilities::new(HostRole::Workspace, false, false).unwrap();
    send(&mut peer, 0, elevated, OPENING_LIMIT).unwrap();
    let mut conn = Connection::new(socket, HostRole::Files, Duration::from_secs(2));
    assert_eq!(
        not_written(conn.call_with_evidence(Request::Check)),
        ErrorKind::InvalidData
    );
    assert_eq!(
        not_written(conn.call_with_evidence(Request::Check)),
        ErrorKind::NotConnected
    );
    assert!(written(conn, peer).is_empty());

    // No time left: not even the opening is written.
    let (socket, mut peer) = UnixStream::pair().unwrap();
    let mut conn = Connection::new(socket, HostRole::Files, Duration::ZERO);
    assert_eq!(
        not_written(conn.call_with_evidence(Request::Check)),
        ErrorKind::TimedOut
    );
    drop(conn);
    assert_eq!(peer.read(&mut [0]).unwrap(), 0);
}

#[test]
fn a_peer_lost_before_the_request_is_not_written() {
    let (mut conn, local, mut peer) = files_peer_within(Duration::from_secs(2));
    drop(local);
    conn.negotiate().unwrap();
    let _: Opening = recv(&mut peer, 0, OPENING_LIMIT).unwrap();
    drop(peer);
    assert_ne!(
        not_written(conn.call_with_evidence(Request::Check)),
        ErrorKind::NotConnected
    );
    assert_eq!(
        not_written(conn.call_with_evidence(Request::Check)),
        ErrorKind::NotConnected
    );
}

#[test]
fn a_write_deadline_on_a_full_socket_is_not_written() {
    let (mut conn, mut local, peer) = files_peer_within(Duration::from_millis(200));
    conn.negotiate().unwrap();
    // Shared file status: fill without blocking, then restore blocking mode.
    // Single bytes take whatever space a low-water mark left.
    local.set_nonblocking(true).unwrap();
    let mut filled = 0;
    for size in [4096, 1] {
        loop {
            match local.write(&[0; 4096][..size]) {
                Ok(n) => filled += n,
                Err(error) if error.kind() == ErrorKind::WouldBlock => break,
                Err(error) => panic!("{error}"),
            }
        }
    }
    local.set_nonblocking(false).unwrap();
    drop(local);
    assert_eq!(
        not_written(conn.call_with_evidence(Request::Check)),
        ErrorKind::TimedOut
    );
    let rest = written(conn, peer);
    assert_eq!(rest.len(), filled);
    assert!(rest.iter().all(|&byte| byte == 0));
}

#[test]
fn a_deadline_after_the_request_was_written_is_unconfirmed() {
    let (mut conn, local, peer) = files_peer_within(Duration::from_millis(100));
    drop(local);
    assert_eq!(
        unconfirmed(conn.call_with_evidence(Request::Check)),
        ErrorKind::TimedOut
    );
    assert_eq!(
        not_written(conn.call_with_evidence(Request::Check)),
        ErrorKind::NotConnected
    );
    assert_eq!(written(conn, peer), CHECK_1);
}

#[test]
fn cut_or_mismatched_replies_and_bodies_are_unconfirmed() {
    let preview = || Request::Preview {
        path: "src/file".into(),
    };
    let mut page = Vec::new();
    crate::respond(
        &mut page,
        1,
        Reply::Preview {
            path: "src/file".into(),
            text: "abc".into(),
            cursor: 1,
            offset: 0,
            total: 3,
        },
    )
    .unwrap();
    let (mut conn, peer) = files_peer(&[&page]);
    assert!(matches!(
        conn.call_with_evidence(preview()),
        Ok(Reply::Preview { text, .. }) if text == "abc"
    ));
    assert_eq!(written(conn, peer), frame(1, preview()));

    let checked = frame(1, Reply::Checked);
    let cases: [(Request, &[u8]); 7] = [
        (Request::Check, b""),
        (Request::Check, &checked[..2]),
        (Request::Check, &checked[..checked.len() - 1]),
        (Request::Check, &frame(2, Reply::Checked)),
        (Request::Check, &frame(1, Reply::Released)),
        (preview(), &page[..page.len() - 1]),
        (preview(), &page[..page.len() - 7]),
    ];
    for (request, reply) in cases {
        let sent = frame(1, &request);
        let (mut conn, peer) = files_peer(&[reply]);
        unconfirmed(conn.call_with_evidence(request));
        assert_eq!(written(conn, peer), sent);
    }
}

#[test]
fn legacy_v2_check_with_cached_discovery_and_truncated_reply() {
    const CHECK: &[u8] = CHECK_1;
    const CHECKED: &[u8] = b"\0\0\0\x25{\"version\":2,\"id\":1,\"body\":\"Checked\"}";
    const NEXT_CHECK: &[u8] = b"\0\0\0\x23{\"version\":2,\"id\":2,\"body\":\"Check\"}";

    let (socket, mut peer) = UnixStream::pair().unwrap();
    let files = Capabilities::new(HostRole::Files, false, false).unwrap();
    send(&mut peer, 0, files, OPENING_LIMIT).unwrap();
    assert_eq!(frame(1, Reply::Checked), CHECKED);
    peer.write_all(CHECKED).unwrap();
    let truncated = frame(2, Reply::Checked);
    peer.write_all(&truncated[..truncated.len() - 1]).unwrap();
    peer.shutdown(Shutdown::Write).unwrap();

    let mut conn = Connection::new(socket, HostRole::Files, Duration::from_secs(2));
    conn.negotiate().unwrap();
    conn.negotiate().unwrap();
    assert!(matches!(conn.call(Request::Check), Ok(Reply::Checked)));
    assert!(conn.call(Request::Check).is_err());
    drop(conn);

    assert!(matches!(
        recv::<Opening>(&mut peer, 0, OPENING_LIMIT).unwrap(),
        Opening::Connect(HostRole::Files)
    ));
    let mut requests = Vec::new();
    peer.read_to_end(&mut requests).unwrap();
    assert_eq!(requests, [CHECK, NEXT_CHECK].concat());
}
