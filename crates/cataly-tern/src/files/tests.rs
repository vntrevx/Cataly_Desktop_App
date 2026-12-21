use super::*;
use std::collections::VecDeque;

/// Replays scripted replies and records every request it was sent.
#[derive(Default)]
struct Fake {
    replies: VecDeque<io::Result<Reply>>,
    sent: Vec<String>,
}

impl Host for Fake {
    fn call(&mut self, request: Request) -> io::Result<Reply> {
        self.sent.push(format!("{request:?}"));
        self.replies.pop_front().expect("unscripted request")
    }

    fn close(self) {}
}

fn session(replies: impl IntoIterator<Item = Reply>) -> Session<Fake> {
    Session {
        host: Some(Fake {
            replies: replies.into_iter().map(Ok).collect(),
            sent: Vec::new(),
        }),
        state: State::default(),
    }
}

fn sent(session: &Session<Fake>) -> &[String] {
    &session.host.as_ref().unwrap().sent
}

fn entries(names: &[&str]) -> Vec<Entry> {
    names
        .iter()
        .map(|name| Entry {
            name: (*name).into(),
            directory: false,
        })
        .collect()
}

fn listing(names: &[&str], partial: bool) -> Reply {
    Reply::Listing {
        root: "/p".into(),
        dir: String::new(),
        entries: entries(names),
        partial,
    }
}

fn page(dir: &str, names: &[&str], next: Option<u64>, skipped: bool) -> Reply {
    Reply::DirectoryPage {
        root: "/p".into(),
        dir: dir.into(),
        entries: entries(names),
        next,
        skipped,
    }
}

fn preview(path: &str, text: &str, offset: u64, total: u64, cursor: u64) -> Reply {
    Reply::Preview {
        path: path.into(),
        text: text.into(),
        offset,
        total,
        cursor,
    }
}

fn snapshot(session: &Session<Fake>) -> serde_json::Value {
    serde_json::to_value(&session.state).unwrap()
}

#[test]
fn more_replaces_the_page_and_a_restart_begins_again() {
    let mut s = session([
        page("src", &["a"], Some(1), false),
        page("src", &["b"], None, true),
        page("src", &["a"], Some(3), false),
    ]);
    s.apply(Command::List("src".into()));
    s.apply(Command::More);
    let json = snapshot(&s);
    assert_eq!(
        json["entries"],
        serde_json::json!([{"name": "b", "directory": false}])
    );
    assert_eq!(
        (json["page"].as_u64(), json["more"].as_bool()),
        (Some(2), Some(false))
    );
    assert_eq!(json["skipped"], true);
    // The last page has no cursor: refused locally, nothing sent.
    s.apply(Command::More);
    assert_eq!((s.state.error, sent(&s).len()), (Some(NO_MORE), 2));
    s.apply(Command::List("src".into()));
    assert_eq!(
        (s.state.page, s.state.next, s.state.error),
        (1, Some(3), None)
    );
    assert!(sent(&s)[2].contains("cursor: None"));
}

#[test]
fn a_failed_page_ends_the_stream_but_keeps_the_entries() {
    let mut s = session([
        page("", &["a"], Some(1), false),
        Reply::Error(Fault::Changed),
    ]);
    s.apply(Command::List(String::new()));
    s.apply(Command::More);
    assert_eq!((s.state.next, s.state.page), (None, 1));
    assert_eq!((s.state.entries.len(), s.state.error), (1, Some(CHANGED)));
}

#[test]
fn a_failed_comparison_drops_the_diff_and_keeps_the_pin_without_recapturing() {
    let mut s = session([
        Reply::FileBaseline {
            baseline: 1,
            path: "a.txt".into(),
            bytes: 3,
        },
        preview("a.txt", "--- before\n+++ after\n", 0, 21, 2),
        Reply::Error(Fault::Changed),
        Reply::Error(Fault::Missing),
        Reply::Error(Fault::Changed),
    ]);
    s.apply(Command::Pin("a.txt".into()));
    s.apply(Command::Compare);
    assert!(
        s.state
            .view
            .as_ref()
            .is_some_and(|v| v.diff && v.offset == 0)
    );
    s.apply(Command::Compare);
    assert!(s.state.view.is_none());
    assert_eq!(s.state.error, Some(PIN_CHANGED));
    assert_eq!(snapshot(&s)["pin"], "a.txt");
    // Pinning again needs an explicit release first.
    s.apply(Command::Pin("a.txt".into()));
    assert_eq!(s.state.error, Some(PINNED));
    s.apply(Command::Compare);
    assert!(s.state.view.is_none() && s.state.pin.is_some());
    // The host no longer holds this baseline: nothing is pinned.
    s.apply(Command::Release);
    assert!(s.state.pin.is_none() && s.state.error.is_none());
    let baselines = sent(&s)
        .iter()
        .filter(|r| r.starts_with("BaselineFile"))
        .count();
    assert_eq!((baselines, sent(&s).len()), (1, 5));
}

#[test]
fn page_turns_stay_within_the_file_and_a_changed_file_ends_the_view() {
    let mut s = session([
        preview("a.txt", "abcde", 0, 10, 1),
        preview("a.txt", "fghij", 5, 10, 2),
        Reply::Error(Fault::NotText),
        Reply::Error(Fault::Changed),
    ]);
    s.apply(Command::Preview("a.txt".into()));
    s.apply(Command::Prev);
    assert_eq!(s.state.error, Some(NO_PAGE));
    s.apply(Command::Next);
    s.apply(Command::Next);
    assert_eq!((s.state.error, sent(&s).len()), (Some(NO_PAGE), 2));
    // The host keeps the selection after another fault: the page stays.
    s.apply(Command::Prev);
    assert!(s.state.view.as_ref().is_some_and(|v| v.cursor == 2));
    s.apply(Command::Prev);
    assert!(s.state.view.is_none());
    assert!(sent(&s)[3].contains("cursor: 2, forward: false"));
}

#[test]
fn a_turn_to_another_path_ends_the_session() {
    let mut s = session([
        preview("a.txt", "abcde", 0, 10, 1),
        preview("b.txt", "fghij", 5, 10, 2),
    ]);
    s.apply(Command::Preview("a.txt".into()));
    s.apply(Command::Next);
    let json = snapshot(&s);
    assert_eq!(json.get("view"), None);
    assert_eq!(json["disconnected"], true);
    assert_eq!(json["error"], DISCONNECTED);
}

fn lines(input: &str, replies: Vec<io::Result<Reply>>) -> (io::Result<()>, Vec<serde_json::Value>) {
    let mut out = Vec::new();
    let fake = Fake {
        replies: replies.into(),
        sent: Vec::new(),
    };
    let result = serve(input.as_bytes(), &mut out, move || Ok(fake));
    let values = out
        .split(|&b| b == b'\n')
        .filter(|line| !line.is_empty())
        .map(|line| serde_json::from_slice(line).unwrap())
        .collect();
    (result, values)
}

#[test]
fn complete_open_displays_its_listing_without_a_next_page() {
    let (result, out) = lines(
        "{\"open\":\"/p\"}\n\"more\"\n",
        vec![Ok(listing(&["한글.txt"], false))],
    );
    result.unwrap();
    assert_eq!(out.len(), 2);
    assert_eq!(out[0]["dir"], "");
    assert_eq!(out[0]["page"], 1);
    assert_eq!(out[0]["more"], false);
    assert_eq!(out[0]["skipped"], false);
    assert_eq!(
        out[0]["entries"],
        serde_json::json!([{"name": "한글.txt", "directory": false}])
    );
    assert_eq!(out[1]["entries"], out[0]["entries"]);
    assert_eq!(out[1]["error"], NO_MORE);
}

#[test]
fn partial_open_displays_the_resumable_page_even_when_it_is_empty() {
    let (result, out) = lines(
        "{\"open\":\"/p\"}\n\"more\"\n",
        vec![
            Ok(listing(&["legacy.txt"], true)),
            Ok(page("", &[], Some(2), true)),
            Ok(page("", &["after.txt"], None, true)),
        ],
    );
    result.unwrap();
    assert_eq!(out.len(), 2);
    assert_eq!(out[0]["page"], 1);
    assert_eq!(out[0]["entries"], serde_json::json!([]));
    assert_eq!(out[0]["more"], true);
    assert_eq!(out[0]["skipped"], true);
    assert_eq!(out[1]["page"], 2);
    assert_eq!(
        out[1]["entries"],
        serde_json::json!([{"name": "after.txt", "directory": false}])
    );
    assert_eq!(out[1]["more"], false);
    assert_eq!(out[1]["skipped"], true);
}

#[test]
fn text_bytes_survive_the_line_and_a_lost_host_ends_the_session() {
    let text = "\t한글 e\u{301}\r\n\u{1b}[31m\"\\\u{2028}\n";
    let (result, out) = lines(
        "{\"open\":\"/p\"}\n{\"preview\":\"a.txt\"}\n{\"list\":\"\"}\n\"more\"\n",
        vec![
            Ok(listing(&["a.txt"], false)),
            Ok(preview("a.txt", text, 0, text.len() as u64, 3)),
            Err(ErrorKind::BrokenPipe.into()),
        ],
    );
    result.unwrap();
    assert_eq!(out.len(), 3);
    assert_eq!(
        (out[0]["page"].as_u64(), out[0].get("view")),
        (Some(1), None)
    );
    assert_eq!(out[1]["view"]["text"], text);
    assert_eq!(out[1]["view"]["diff"], false);
    assert_eq!(out[2]["disconnected"], true);
    assert_eq!(out[2]["error"], DISCONNECTED);
    assert_eq!(out[2]["view"]["text"], text);
}

#[test]
fn a_comparison_of_another_path_ends_the_session_without_recapture() {
    let diff = "--- before\n+++ after\n";
    let (result, out) = lines(
        "{\"open\":\"/p\"}\n{\"pin\":\"a.txt\"}\n\"compare\"\n\"release\"\n{\"pin\":\"a.txt\"}\n",
        vec![
            Ok(listing(&["a.txt", "b.txt"], false)),
            Ok(Reply::FileBaseline {
                baseline: 2,
                path: "a.txt".into(),
                bytes: 1,
            }),
            // Valid by the protocol, but not the pinned file. Any later
            // request would find no scripted reply and panic.
            Ok(preview("b.txt", diff, 0, diff.len() as u64, 3)),
        ],
    );
    result.unwrap();
    assert_eq!(out.len(), 3);
    assert_eq!(out[2].get("view"), None);
    assert_eq!(out[2]["disconnected"], true);
    assert_eq!(out[2]["error"], DISCONNECTED);
}

#[test]
fn commands_need_one_open_and_a_bounded_terminated_line() {
    for input in [
        "\"more\"\n".to_owned(),
        "{\"open\":\"/p\"}\n{\"open\":\"/p\"}\n".to_owned(),
        "{\"open\":\"/p\"}\n\"more\"".to_owned(),
        format!("{{\"open\":\"/{}\"}}\n", "a".repeat(MAX_COMMAND)),
    ] {
        let (result, _) = lines(&input, vec![Ok(listing(&[], false))]);
        assert_eq!(result.unwrap_err().kind(), ErrorKind::InvalidData);
    }
    let (result, out) = lines("{\"open\":\"/p\"}\n", vec![Ok(listing(&[], false))]);
    assert!(result.is_ok() && out.len() == 1);
    // A host that cannot start is reported once, then the helper stops.
    let mut out = Vec::new();
    serve::<Fake>("{\"open\":\"/p\"}\n\"more\"\n".as_bytes(), &mut out, || {
        Err(ErrorKind::PermissionDenied.into())
    })
    .unwrap();
    let value: serde_json::Value = serde_json::from_slice(&out).unwrap();
    assert_eq!(
        (value["error"].as_str(), value["disconnected"].as_bool()),
        (Some(NO_HOST), Some(true))
    );
}
