#![cfg(any(target_os = "linux", target_os = "macos"))]

use cataly_protocol::{self as wire, Connection, Fault, HostLaunch, Reply, Request, ReviewSide};
use std::fs;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::Child;
use tempfile::tempdir;

#[path = "support/host_path.rs"]
mod host_path;
use host_path::test_host;

struct Host {
    control: Connection,
    _hints: Option<UnixStream>,
    // Fields drop in declaration order: close both channels before waiting.
    _child: Reap,
}

struct Reap(Child);

impl Host {
    fn spawn(launch: HostLaunch<'_>) -> Self {
        let host = launch.spawn(test_host().as_ref()).unwrap();
        Self {
            control: host.connection,
            _hints: host.hints,
            _child: Reap(host.child),
        }
    }

    fn call(&mut self, window: u64, request: Request) -> Reply {
        let request = if window == 0 {
            request
        } else {
            Request::InWindow {
                window,
                request: Box::new(request),
            }
        };
        self.control.call(request).unwrap()
    }

    fn window(&mut self) -> u64 {
        match self.call(0, Request::OpenWindow) {
            Reply::Window { window } => window,
            other => panic!("expected a new window, got {other:?}"),
        }
    }

    fn open(&mut self, window: u64, root: &Path) {
        let path = root.canonicalize().unwrap();
        let request = Request::Open {
            path: path.to_str().unwrap().into(),
        };
        assert!(
            matches!(self.call(window, request), Reply::Listing { root, .. } if Path::new(&root) == path)
        );
    }

    /// Returns `(offset, text, cursor)` of a page reply.
    fn page(&mut self, window: u64, request: Request) -> (u64, String, u64) {
        match self.call(window, request) {
            Reply::Preview {
                offset,
                text,
                cursor,
                ..
            } => (offset, text, cursor),
            other => panic!("expected a page, got {other:?}"),
        }
    }

    fn fault(&mut self, window: u64, request: Request) -> Fault {
        match self.call(window, request) {
            Reply::Error(fault) => fault,
            other => panic!("expected a fault, got {other:?}"),
        }
    }

    fn file_baseline(&mut self, window: u64, expected_bytes: usize) -> u64 {
        match self.call(window, baseline_file()) {
            Reply::FileBaseline {
                baseline,
                path,
                bytes,
            } => {
                assert_eq!((path.as_str(), bytes), ("note.txt", expected_bytes as u64));
                baseline
            }
            other => panic!("expected a file baseline, got {other:?}"),
        }
    }

    fn file_patch(&mut self, window: u64, baseline: u64, expected_text: &str) -> u64 {
        match self.call(window, Request::CompareFile { baseline }) {
            Reply::Preview {
                path,
                offset,
                total,
                cursor,
                text,
            } => {
                assert_eq!(
                    (path.as_str(), offset, total, text.as_str()),
                    ("note.txt", 0, expected_text.len() as u64, expected_text)
                );
                cursor
            }
            other => panic!("expected a file patch, got {other:?}"),
        }
    }
}

// The host's page stride: MAX_TEXT less one 4096 B line and its CRLF. The
// fixture uses it only to place seams; every assertion compares replies.
const STRIDE: usize = wire::MAX_TEXT - 4098;

/// Appends Hangul lines with CRLF, LF and lone CR endings so that `b` ends
/// with LF exactly at `end`.
fn lines_to(b: &mut Vec<u8>, end: usize) {
    let mut n = 0;
    while end - b.len() > 2100 {
        n += 1;
        b.extend("가".repeat(n * 37 % 600 + 1).as_bytes());
        b.extend(["\r\n", "\n", "\r"][n % 3].as_bytes());
    }
    b.resize(end - 1, b'a');
    b.push(b'\n');
}

/// Page 1 starts after a CRLF split by its seam, a 3000 B Hangul line crosses
/// page 2's seam mid-character, and the last page is wider than a stride.
fn paged() -> Vec<u8> {
    let mut b = Vec::new();
    lines_to(&mut b, STRIDE - 1);
    b.extend(b"\r\n");
    lines_to(&mut b, 2 * STRIDE - 1000);
    b.extend("가".repeat(1000).as_bytes());
    b.extend(b"\r\n");
    lines_to(&mut b, wire::MAX_TEXT + 2 * STRIDE);
    b
}

impl Drop for Reap {
    fn drop(&mut self) {
        if std::thread::panicking() {
            let _ = self.0.kill();
            let _ = self.0.wait();
        } else {
            assert!(self.0.wait().unwrap().success());
        }
    }
}

fn preview() -> Request {
    Request::Preview {
        path: "note.txt".into(),
    }
}

fn baseline_file() -> Request {
    Request::BaselineFile {
        path: "note.txt".into(),
    }
}

#[test]
fn file_comparison_accepts_two_mib_and_preserves_crlf() {
    use std::os::unix::fs::FileExt;

    let root = tempdir().unwrap();
    let path = root.path().join("note.txt");
    let line = "x".repeat(2046) + "\r\n";
    let mut source = line.repeat(1024).into_bytes();
    let middle = 512 * line.len();
    let context = b"zero\r\none\r\ntwo\r\nold\r\nfour\r\nfive\r\nsix\r\n";
    source[middle..middle + context.len()].copy_from_slice(context);
    let bytes = source.len();
    fs::write(&path, source).unwrap();

    let mut host = Host::spawn(HostLaunch::Files);
    host.open(0, root.path());
    let baseline = host.file_baseline(0, bytes);
    let file = fs::OpenOptions::new().write(true).open(&path).unwrap();
    let edit = middle + b"zero\r\none\r\ntwo\r\n".len();
    file.write_all_at("새".as_bytes(), edit as u64).unwrap();
    host.file_patch(
        0,
        baseline,
        concat!(
            "--- before\n+++ after\n@@ -513,7 +513,7 @@\n",
            " zero\r\n one\r\n two\r\n-old\r\n+새\r\n four\r\n five\r\n six\r\n"
        ),
    );

    // Extend by exactly one valid UTF-8 byte, without overflowing any line limit.
    file.write_all_at(b"x", bytes as u64).unwrap();
    assert_eq!(
        host.fault(0, Request::CompareFile { baseline }),
        Fault::TooLarge
    );
    assert!(matches!(
        host.call(0, Request::ReleaseFile { baseline }),
        Reply::Released
    ));
    assert_eq!(host.fault(0, baseline_file()), Fault::TooLarge);
}

#[test]
fn file_comparison_rejects_excess_lines_and_patch_then_recovers() {
    let root = tempdir().unwrap();
    let path = root.path().join("note.txt");
    fs::write(&path, "\r\n".repeat(8192) + "끝").unwrap();

    let mut host = Host::spawn(HostLaunch::Files);
    host.open(0, root.path());
    assert_eq!(host.fault(0, baseline_file()), Fault::TooLarge);

    fs::write(&path, "").unwrap();
    let baseline = host.file_baseline(0, 0);
    let line = "x".repeat(4094) + "\r\n";
    // The input fits even the old byte cap; the unified diff exceeds it.
    fs::write(&path, line.repeat(wire::MAX_TEXT / line.len())).unwrap();
    assert_eq!(
        host.fault(0, Request::CompareFile { baseline }),
        Fault::TooLarge
    );

    fs::write(&path, "끝\r\n").unwrap();
    host.file_patch(0, baseline, "--- before\n+++ after\n@@ -0,0 +1 @@\n+끝\r\n");
}

#[test]
fn file_comparison_isolated_by_window_root_and_review_kind() {
    let dir = tempdir().unwrap();
    let left = dir.path().join("left");
    let right = dir.path().join("right");
    for root in [&left, &right] {
        fs::create_dir(root).unwrap();
        fs::write(root.join("note.txt"), "before\n").unwrap();
    }
    let mut host = Host::spawn(HostLaunch::Files);
    let second = host.window();
    host.open(0, &left);
    host.open(second, &right);

    let ordinary = || Request::Baseline {
        paths: vec!["note.txt".into()],
    };
    let Reply::Review {
        baseline: review, ..
    } = host.call(0, ordinary())
    else {
        panic!("expected a regular review");
    };
    assert_eq!(host.fault(0, baseline_file()), Fault::Busy);
    assert_eq!(
        host.fault(0, Request::CompareFile { baseline: review }),
        Fault::Changed
    );
    assert_eq!(
        host.fault(0, Request::ReleaseFile { baseline: review }),
        Fault::Changed
    );
    assert!(matches!(
        host.call(0, Request::ReleaseReview { baseline: review }),
        Reply::Released
    ));

    let ours = host.file_baseline(0, "before\n".len());
    let theirs = host.file_baseline(second, "before\n".len());
    assert_eq!(host.fault(0, baseline_file()), Fault::Busy);
    assert_eq!(host.fault(0, ordinary()), Fault::Busy);
    for (window, foreign) in [(0, theirs), (second, ours)] {
        assert_eq!(
            host.fault(window, Request::CompareFile { baseline: foreign }),
            Fault::Changed
        );
        assert_eq!(
            host.fault(window, Request::ReleaseFile { baseline: foreign }),
            Fault::Changed
        );
    }

    fs::write(left.join("note.txt"), "after\n").unwrap();
    const PATCH: &str = "--- before\n+++ after\n@@ -1 +1 @@\n-before\n+after\n";
    let cursor = host.file_patch(0, ours, PATCH);
    for request in [
        Request::Compare { baseline: ours },
        Request::ReleaseReview { baseline: ours },
    ] {
        assert_eq!(host.fault(0, request), Fault::Changed);
    }
    let sha256 = wire::review_digest(PATCH.as_bytes());
    for revision in [ours, cursor] {
        for request in [
            Request::PrepareReview {
                revision,
                indices: vec![0],
                instruction: "Review the change.".into(),
            },
            Request::VerifyReview { revision, sha256 },
        ] {
            assert_eq!(host.fault(0, request), Fault::Changed);
        }
    }
    host.file_patch(0, ours, PATCH);

    // A new directory at the same path must not be read through the old baseline.
    fs::rename(&left, dir.path().join("moved")).unwrap();
    fs::create_dir(&left).unwrap();
    fs::write(left.join("note.txt"), "replacement\n").unwrap();
    assert_eq!(
        host.fault(0, Request::CompareFile { baseline: ours }),
        Fault::Changed
    );
    host.open(0, &left);
    assert_eq!(
        host.fault(0, Request::CompareFile { baseline: ours }),
        Fault::Changed
    );
    host.file_baseline(0, "replacement\n".len());
    host.file_patch(second, theirs, "");
}

#[test]
fn failed_preview_spares_cursor_until_successful_single_page_preview() {
    let root = tempdir().unwrap();
    let line = "한글\r\n";
    let source = line.repeat(wire::MAX_TEXT / line.len() + 2);
    fs::write(root.path().join("note.txt"), &source).unwrap();
    let other = root.path().join("other.txt");
    fs::write(&other, b"invalid\0text\n").unwrap();
    let open_other = || Request::Preview {
        path: "other.txt".into(),
    };
    let mut host = Host::spawn(HostLaunch::Files);
    host.open(0, root.path());

    let (offset, first, cursor) = host.page(0, preview());
    assert_eq!(offset, 0);
    assert!(first.len() < source.len());
    assert_eq!(first, source[..first.len()]);
    assert_eq!(host.fault(0, open_other()), Fault::NotText);
    let (offset, tail, cursor) = host.page(
        0,
        Request::Page {
            cursor,
            forward: true,
        },
    );
    assert_eq!(offset, first.len() as u64);
    assert_eq!(tail, source[first.len()..]);

    fs::write(&other, "한 줄\r\n").unwrap();
    let (offset, short, _) = host.page(0, open_other());
    assert_eq!((offset, short.as_str()), (0, "한 줄\r\n"));
    for request in [
        Request::Page {
            cursor,
            forward: false,
        },
        Request::SeekPage { cursor, at: 0 },
    ] {
        assert_eq!(host.fault(0, request), Fault::Changed);
    }
}

#[test]
fn cursors_and_reviews_belong_to_their_root_and_generation() {
    let left = tempdir().unwrap();
    let right = tempdir().unwrap();
    let mut host = Host::spawn(HostLaunch::Files);
    let second = host.window();
    let roots = [
        (0, left.path(), "left\n"),
        (second, right.path(), "right\n"),
    ];
    for (window, root, line) in roots {
        fs::write(root.join("note.txt"), line).unwrap();
        fs::write(
            root.join("pages.txt"),
            line.repeat(wire::MAX_TEXT / line.len() + 2),
        )
        .unwrap();
        host.open(window, root);
    }

    let pages = || Request::Preview {
        path: "pages.txt".into(),
    };
    let next = |cursor| Request::Page {
        cursor,
        forward: true,
    };
    let Reply::Preview { cursor, text, .. } = host.call(0, pages()) else {
        panic!()
    };
    assert!(text.starts_with("left\n"));
    assert!(
        matches!(host.call(second, pages()), Reply::Preview { text, .. } if text.starts_with("right\n"))
    );
    assert!(matches!(
        host.call(second, next(cursor)),
        Reply::Error(Fault::Changed)
    ));
    assert!(
        matches!(host.call(0, next(cursor)), Reply::Preview { text, .. } if text.starts_with("left\n"))
    );
    assert!(matches!(
        host.call(0, next(cursor)),
        Reply::Error(Fault::Changed)
    ));

    let [a, b] = roots.map(|(window, _, _)| {
        let request = Request::Baseline {
            paths: vec!["note.txt".into()],
        };
        let Reply::Review { baseline, .. } = host.call(window, request) else {
            panic!()
        };
        baseline
    });
    assert!(matches!(
        host.call(second, Request::Compare { baseline: a }),
        Reply::Error(Fault::Changed)
    ));
    let read = |revision, side| Request::ReadReview {
        revision,
        index: 0,
        side,
    };
    for ((window, root, original), baseline) in roots.into_iter().zip([a, b]) {
        let updated = format!("updated {original}");
        fs::write(root.join("note.txt"), &updated).unwrap();
        let Reply::Review { revision, .. } = host.call(window, Request::Compare { baseline })
        else {
            panic!()
        };
        assert!(matches!(
            host.call(window, read(baseline, ReviewSide::Before)),
            Reply::Error(Fault::Changed)
        ));
        let other = if window == 0 { second } else { 0 };
        assert!(matches!(
            host.call(other, read(revision, ReviewSide::Before)),
            Reply::Error(Fault::Changed)
        ));
        assert!(
            matches!(host.call(window, read(revision, ReviewSide::Before)), Reply::Preview { text, .. } if text == original)
        );
        assert!(
            matches!(host.call(window, read(revision, ReviewSide::After)), Reply::Preview { text, .. } if text == updated)
        );
    }
}

#[test]
fn seek_page_lands_on_sequential_pages_and_spares_live_cursors() {
    use std::os::unix::fs::FileExt;
    use std::time::{Duration, SystemTime};

    let left = tempdir().unwrap();
    let right = tempdir().unwrap();
    let bytes = paged();
    let total = bytes.len() as u64;
    let path = left.path().join("pages.txt");
    fs::write(&path, &bytes).unwrap();
    let mut bad = bytes.clone();
    bad[STRIDE * 3 / 2] = 0;
    fs::write(left.path().join("bad.txt"), &bad).unwrap();
    let other = "오른쪽\r\n".repeat(wire::MAX_TEXT / 8);
    fs::write(right.path().join("pages.txt"), &other).unwrap();
    let mut host = Host::spawn(HostLaunch::Files);
    let second = host.window();
    host.open(0, left.path());
    host.open(second, right.path());
    let open = |path: &str| Request::Preview { path: path.into() };
    let turn = |cursor, forward| Request::Page { cursor, forward };
    let seek = |cursor, at| Request::SeekPage { cursor, at };

    let (offset, text, mut cursor) = host.page(0, open("pages.txt"));
    let mut pages = vec![(offset, text)];
    loop {
        let end = pages.last().map(|(o, t)| o + t.len() as u64).unwrap();
        if end == total {
            break;
        }
        let (offset, text, next) = host.page(0, turn(cursor, true));
        assert_eq!(offset, end);
        pages.push((offset, text));
        cursor = next;
    }
    assert_eq!(pages.len(), 3);
    assert!(pages[2].1.len() > STRIDE);
    assert_eq!(
        pages
            .iter()
            .map(|p| p.1.as_str())
            .collect::<String>()
            .as_bytes(),
        bytes
    );

    // Out of range or past either end: the live cursor survives.
    for request in [
        seek(cursor, total),
        seek(cursor, u64::MAX),
        turn(cursor, true),
    ] {
        assert_eq!(host.fault(0, request), Fault::InvalidPath);
    }
    for (i, (offset, text)) in pages.iter().enumerate() {
        let len = text.len() as u64;
        for at in [*offset, offset + len / 2, offset + len - 1] {
            let stale = cursor;
            let (o, t, c) = host.page(0, seek(cursor, at));
            assert_eq!((o, &t), (*offset, text), "byte {at}");
            assert_eq!(host.fault(0, seek(stale, at)), Fault::Changed);
            assert_eq!(host.fault(0, turn(stale, false)), Fault::Changed);
            // Neighbours are adjacent, as if walked from the start.
            let (forward, near) = if i + 1 < pages.len() {
                (true, i + 1)
            } else {
                (false, i - 1)
            };
            let (o, t, c) = host.page(0, turn(c, forward));
            assert_eq!((o, &t), (pages[near].0, &pages[near].1));
            let (o, _, c) = host.page(0, turn(c, !forward));
            assert_eq!(o, *offset);
            cursor = c;
        }
    }
    let (_, _, c) = host.page(0, seek(cursor, 0));
    assert_eq!(host.fault(0, turn(c, false)), Fault::InvalidPath);
    cursor = c;

    // Cursors never cross windows, and a foreign cursor spares both.
    let (_, text, theirs) = host.page(second, open("pages.txt"));
    assert!(text.starts_with("오른쪽\r\n"));
    assert_eq!(host.fault(second, seek(cursor, 0)), Fault::Changed);
    assert_eq!(host.fault(0, seek(theirs, 0)), Fault::Changed);
    assert_eq!(host.fault(0, turn(theirs, true)), Fault::Changed);
    let (o, _, theirs) = host.page(second, seek(theirs, other.len() as u64 - 1));
    assert!(o > 0);
    let (o, _, _) = host.page(0, seek(cursor, total - 1));
    assert_eq!(o, pages[2].0);

    // A malformed page leaves the cursor live; later valid pages stay reachable.
    let (o, _, cursor) = host.page(0, open("bad.txt"));
    assert_eq!(o, 0);
    assert_eq!(host.fault(0, turn(cursor, true)), Fault::NotText);
    assert_eq!(host.fault(0, seek(cursor, pages[1].0)), Fault::NotText);
    let (o, t, c) = host.page(0, seek(cursor, total - 1));
    assert_eq!((o, &t), (pages[2].0, &pages[2].1));
    assert_eq!(host.fault(0, turn(c, false)), Fault::NotText);
    let (o, t, _) = host.page(0, seek(c, pages[0].1.len() as u64 - 1));
    assert_eq!((o, &t), (0, &pages[0].1));

    // A same-length edit or replacement discards the selection.
    let (_, _, c) = host.page(0, open("pages.txt"));
    let file = fs::OpenOptions::new().write(true).open(&path).unwrap();
    file.write_all_at("나".as_bytes(), 0).unwrap();
    file.set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(1))
        .unwrap();
    drop(file);
    for request in [seek(c, total - 1), seek(c, 0), turn(c, true)] {
        assert_eq!(host.fault(0, request), Fault::Changed);
    }
    let (_, text, c) = host.page(0, open("pages.txt"));
    assert!(text.starts_with("나"));
    let copy = left.path().join("copy.txt");
    fs::write(&copy, &bytes).unwrap();
    fs::rename(&copy, &path).unwrap();
    for request in [seek(c, total - 1), turn(c, true)] {
        assert_eq!(host.fault(0, request), Fault::Changed);
    }
    let (o, _, _) = host.page(second, turn(theirs, false));
    assert_eq!(o, 0);
}

#[test]
fn closing_primary_frees_capacity_without_rerouting_implicit_requests() {
    let root = tempdir().unwrap();
    fs::write(root.path().join("note.txt"), "survivor").unwrap();
    let mut host = Host::spawn(HostLaunch::Files);
    let second = host.window();
    host.open(second, root.path());
    for _ in 2..8 {
        host.window();
    }
    assert!(matches!(
        host.call(0, Request::OpenWindow),
        Reply::Error(Fault::Capacity)
    ));
    let nested = Request::InWindow {
        window: second,
        request: Box::new(preview()),
    };
    assert!(matches!(
        host.call(second, nested),
        Reply::Error(Fault::Denied)
    ));
    assert!(matches!(
        host.call(0, Request::CloseWindow { window: 0 }),
        Reply::WindowClosed { .. }
    ));
    assert!(matches!(
        host.call(0, preview()),
        Reply::Error(Fault::Changed)
    ));
    assert!(
        matches!(host.call(second, preview()), Reply::Preview { text, .. } if text == "survivor")
    );
    let replacement = host.window();
    assert!(matches!(
        host.call(replacement, preview()),
        Reply::Error(Fault::Denied)
    ));
    let close = || Request::CloseWindow { window: second };
    assert!(matches!(host.call(0, close()), Reply::WindowClosed { .. }));
    host.window();
    assert!(matches!(
        host.call(second, preview()),
        Reply::Error(Fault::Changed)
    ));
    assert!(matches!(
        host.call(0, close()),
        Reply::Error(Fault::Changed)
    ));
}

#[test]
fn oversized_requests_keep_review_state_and_request_ids() {
    let left = tempdir().unwrap();
    let right = tempdir().unwrap();
    let mut host = Host::spawn(HostLaunch::Files);
    // Locally rejected before any frame: the host never sees it.
    let huge = |path: &str, count| Request::Baseline {
        paths: vec![path.repeat(count)],
    };
    assert!(matches!(
        host.call(0, huge("x", wire::MAX_TEXT)),
        Reply::Error(Fault::TooLarge)
    ));
    // `Host::window` checks the host's window ID against the request ID.
    let second = host.window();
    let roots = [(0, left.path()), (second, right.path())];
    let revisions = roots.map(|(window, root)| {
        fs::write(root.join("note.txt"), "before\n").unwrap();
        host.open(window, root);
        let request = Request::Baseline {
            paths: vec!["note.txt".into()],
        };
        let Reply::Review { baseline, .. } = host.call(window, request) else {
            panic!()
        };
        fs::write(root.join("note.txt"), format!("after {window}\n")).unwrap();
        let Reply::Review { revision, .. } = host.call(window, Request::Compare { baseline })
        else {
            panic!()
        };
        revision
    });

    for (window, _) in roots {
        // 8 KiB of raw text that JSON escaping inflates sixfold.
        assert!(matches!(
            host.call(window, huge("\u{1}", wire::MAX_TEXT / 16)),
            Reply::Error(Fault::TooLarge)
        ));
    }
    for ((window, _), revision) in roots.into_iter().zip(revisions) {
        let read = |side| Request::ReadReview {
            revision,
            index: 0,
            side,
        };
        assert!(
            matches!(host.call(window, read(ReviewSide::Before)), Reply::Preview { text, .. } if text == "before\n")
        );
        assert!(
            matches!(host.call(window, read(ReviewSide::After)), Reply::Preview { text, .. } if text == format!("after {window}\n"))
        );
    }
    host.window();
}

#[cfg(target_os = "linux")]
fn edit_offer(host: &mut Host, window: u64) -> Request {
    let prepare = Request::PrepareEdit {
        paths: vec!["note.txt".into()],
        instruction: "Capitalize the first word.".into(),
    };
    let Reply::ReviewBundle {
        revision, sha256, ..
    } = host.call(window, prepare)
    else {
        panic!()
    };
    let Reply::TurnOffer {
        session, phrase, ..
    } = host.call(window, Request::OfferTurn { revision, sha256 })
    else {
        panic!()
    };
    Request::DecideTurn {
        session,
        input: phrase,
    }
}

#[cfg(target_os = "linux")]
#[test]
fn edit_approval_cannot_cross_windows_or_survive_revocation() {
    use std::os::unix::fs::PermissionsExt;

    let records = tempdir().unwrap();
    fs::set_permissions(records.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let left = tempdir().unwrap();
    let right = tempdir().unwrap();
    let inert = Path::new("/bin/false");
    let mut host = Host::spawn(HostLaunch::Local {
        guard: inert,
        engine: inert,
        port: "11434",
        model: "synthetic",
        records: &records.path().canonicalize().unwrap(),
        keep_history: false,
        standby: false,
    });
    let second = host.window();
    fs::write(left.path().join("note.txt"), "left").unwrap();
    fs::write(right.path().join("note.txt"), "right").unwrap();
    host.open(0, left.path());
    host.open(second, right.path());
    let injected = edit_offer(&mut host, 0);
    assert!(matches!(
        host.call(second, injected),
        Reply::Error(Fault::Denied)
    ));
    let stale = edit_offer(&mut host, second);
    assert!(matches!(host.call(0, Request::Revoke), Reply::Revoked));
    assert!(matches!(
        host.call(second, stale),
        Reply::Error(Fault::Denied)
    ));
    for (window, expected) in [(0, "left"), (second, "right")] {
        assert!(
            matches!(host.call(window, preview()), Reply::Preview { text, .. } if text == expected)
        );
    }
    assert!(matches!(host.call(0, Request::WatchTurns), Reply::Turns(turns) if turns.is_empty()));
    drop(host);
    assert!(fs::read_dir(records.path()).unwrap().next().is_none());
}
