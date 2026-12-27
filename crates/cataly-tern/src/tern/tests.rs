use super::*;
use crate::project::{MAX_ENTRIES, MAX_TEXT};
use serde_json::{Value, json};
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

/// The canonical project root inside a fresh temporary directory.
fn project() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("project");
    fs::create_dir(&root).unwrap();
    (dir, root)
}

fn populate(dir: &Path, count: usize) {
    fs::create_dir_all(dir).unwrap();
    for i in 0..count {
        fs::write(dir.join(format!("{i:04}")), "").unwrap();
    }
}

fn open(root: &Path) -> String {
    json!({ "open": root.to_str().unwrap() }).to_string()
}

/// Sends one command line and returns the snapshot it answered.
fn send(session: &mut Session, line: &str) -> Value {
    let mut out = Vec::new();
    session
        .run(&mut format!("{line}\n").as_bytes(), &mut out)
        .unwrap();
    serde_json::from_slice(out.strip_suffix(b"\n").unwrap()).unwrap()
}

fn opened(root: &Path) -> Session {
    let mut session = Session::new();
    let first = send(&mut session, &open(root));
    assert_eq!(first.get("error"), None, "{first}");
    session
}

/// Runs a whole input stream, as the plugin's process would.
fn serve_all(input: &str) -> (io::Result<()>, Vec<Value>) {
    let mut out = Vec::new();
    let result = serve(input.as_bytes(), &mut out);
    let values = out
        .split(|&b| b == b'\n')
        .filter(|line| !line.is_empty())
        .map(|line| serde_json::from_slice(line).unwrap())
        .collect();
    (result, values)
}

fn names(page: &Value) -> Vec<&str> {
    page["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["name"].as_str().unwrap())
        .collect()
}

#[test]
fn a_full_page_promises_another_only_when_a_usable_row_follows() {
    let (_dir, root) = project();
    // Exactly one full page at the root: `over` and the rest.
    populate(&root, MAX_ENTRIES - 1);
    populate(&root.join("over"), MAX_ENTRIES + 1);
    let (result, out) = serve_all(&format!(
        "{}\n\"more\"\n{{\"list\":\"over\"}}\n\"more\"\n\"more\"\n",
        open(&root)
    ));
    result.unwrap();
    assert_eq!(out.len(), 5);
    assert_eq!(
        (
            &out[0]["dir"],
            &out[0]["page"],
            &out[0]["more"],
            &out[0]["skipped"]
        ),
        (&json!(""), &json!(1), &json!(false), &json!(false))
    );
    assert_eq!(names(&out[0]).len(), MAX_ENTRIES);
    assert_eq!(
        out[0]["entries"][0],
        json!({"name": "over", "directory": true})
    );
    // No empty page follows a complete one.
    assert_eq!(out[1]["error"], NO_MORE);
    assert_eq!(out[1]["entries"], out[0]["entries"]);

    assert_eq!(
        (&out[2]["dir"], &out[2]["page"], &out[2]["more"]),
        (&json!("over"), &json!(1), &json!(true))
    );
    assert_eq!(
        (&out[3]["page"], &out[3]["more"], &out[3]["skipped"]),
        (&json!(2), &json!(false), &json!(false))
    );
    assert_eq!(out[4]["error"], NO_MORE);
    let mut all = names(&out[2]);
    all.extend(names(&out[3]));
    all.sort_unstable();
    all.dedup();
    assert_eq!(all.len(), MAX_ENTRIES + 1);
}

#[test]
fn a_failed_page_ends_the_stream_but_keeps_the_entries_and_a_list_restarts() {
    let (_dir, root) = project();
    populate(&root.join("sub"), MAX_ENTRIES + 1);
    let mut s = opened(&root);
    let first = send(&mut s, r#"{"list":"sub"}"#);
    assert_eq!((&first["page"], &first["more"]), (&json!(1), &json!(true)));
    fs::rename(root.join("sub"), root.join("moved")).unwrap();
    let failed = send(&mut s, "\"more\"");
    assert_eq!(failed["error"], CHANGED);
    assert_eq!(
        (&failed["page"], &failed["more"]),
        (&json!(1), &json!(false))
    );
    assert_eq!(failed["entries"], first["entries"]);
    assert_eq!(send(&mut s, "\"more\"")["error"], NO_MORE);
    let restarted = send(&mut s, r#"{"list":"moved"}"#);
    assert_eq!(
        (
            restarted.get("error"),
            &restarted["page"],
            &restarted["more"]
        ),
        (None, &json!(1), &json!(true))
    );
}

#[test]
fn unsupported_rows_are_skipped_and_never_readable() {
    let (_dir, root) = project();
    fs::write(root.join("a.txt"), "a\n").unwrap();
    symlink("a.txt", root.join("link")).unwrap();
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::ffi::OsStrExt;
        let name = std::ffi::OsStr::from_bytes(b"bad\xff");
        fs::write(root.join(name), "").unwrap();
    }
    let mut s = Session::new();
    let first = send(&mut s, &open(&root));
    assert_eq!(names(&first), ["a.txt"]);
    assert_eq!(
        (&first["skipped"], &first["more"]),
        (&json!(true), &json!(false))
    );
    let link = send(&mut s, r#"{"preview":"link"}"#);
    assert!(link.get("error").is_some() && link.get("view").is_none());
}

#[test]
fn previews_are_lossless_bounded_and_turn_only_within_one_unchanged_file() {
    let (_dir, root) = project();
    let text = "\t한글 e\u{301}\r\n\u{1b}[31m\"\\\u{2028}\n";
    fs::write(root.join("text"), text).unwrap();
    // Three pages; only the last holds a NUL.
    let mut long = "가\n".repeat(MAX_TEXT / 2);
    long.push_str("\0\n");
    fs::write(root.join("long"), &long).unwrap();
    fs::write(root.join("nul"), b"a\0b\n").unwrap();
    fs::write(root.join("latin1"), b"a\xffb\n").unwrap();
    fs::write(root.join("line"), vec![b'z'; 4097]).unwrap();
    let mut s = opened(&root);

    let shown = send(&mut s, r#"{"preview":"text"}"#);
    assert_eq!(shown["view"]["text"], text);
    assert_eq!(
        (&shown["view"]["diff"], &shown["view"]["offset"]),
        (&json!(false), &json!(0))
    );
    let refused = send(&mut s, "\"next\"");
    assert_eq!(refused["error"], NO_PAGE);
    assert_eq!(refused["view"], shown["view"]);

    let first = send(&mut s, r#"{"preview":"long"}"#);
    assert_eq!(first["view"]["total"], long.len());
    assert_eq!(send(&mut s, "\"prev\"")["error"], NO_PAGE);
    let second = send(&mut s, "\"next\"");
    assert!(second.get("error").is_none() && second["view"]["offset"].as_u64() > Some(0));
    // A content fault on a later page keeps the shown page and its cursor.
    let bad = send(&mut s, "\"next\"");
    assert_eq!(bad["error"], "UTF-8 텍스트 파일만 볼 수 있습니다");
    assert_eq!(bad["view"], second["view"]);
    assert_eq!(send(&mut s, "\"prev\"")["view"], first["view"]);

    for (path, error) in [
        ("nul", "UTF-8 텍스트 파일만 볼 수 있습니다"),
        ("latin1", "UTF-8 텍스트 파일만 볼 수 있습니다"),
        ("line", "파일이 너무 크거나 한 줄이 4 KiB를 넘습니다"),
        ("missing", "파일 또는 폴더가 없습니다"),
        ("../escape", "열 수 없는 경로입니다"),
        ("/etc/passwd", "열 수 없는 경로입니다"),
        ("a//b", "열 수 없는 경로입니다"),
    ] {
        let out = send(&mut s, &json!({ "preview": path }).to_string());
        assert_eq!(
            (out["error"].as_str(), out.get("view")),
            (Some(error), None),
            "{path}"
        );
    }

    // A file changed under its cursor ends the view.
    send(&mut s, r#"{"preview":"long"}"#);
    fs::write(root.join("long"), "가\n".repeat(MAX_TEXT)).unwrap();
    let changed = send(&mut s, "\"next\"");
    assert_eq!(
        (changed["error"].as_str(), changed.get("view")),
        (Some(CHANGED), None)
    );
}

#[test]
fn preview_rejects_same_size_replacement_and_edits_in_both_directions() {
    let (_dir, root) = project();
    let path = root.join("page.txt");
    let original = "한글\r\n".repeat(MAX_TEXT / 3);
    fs::write(&path, &original).unwrap();
    let mut s = opened(&root);
    let first = send(&mut s, r#"{"preview":"page.txt"}"#);
    let second = send(&mut s, "\"next\"");
    let third = send(&mut s, "\"next\"");
    assert_eq!(send(&mut s, "\"prev\"")["view"], second["view"]);
    assert_eq!(send(&mut s, "\"prev\"")["view"], first["view"]);
    let mut text = String::new();
    for page in [&first, &second, &third] {
        assert_eq!(page["view"]["offset"], text.len());
        text.push_str(page["view"]["text"].as_str().unwrap());
    }
    assert_eq!(text, original);

    let replacement = root.join("replacement.txt");
    fs::write(&replacement, &original).unwrap();
    fs::rename(&replacement, &path).unwrap();
    let stale = send(&mut s, "\"next\"");
    assert_eq!(stale["error"], CHANGED);
    assert!(stale.get("view").is_none());

    send(&mut s, r#"{"preview":"page.txt"}"#);
    send(&mut s, "\"next\"");
    let mut f = fs::OpenOptions::new().write(true).open(&path).unwrap();
    f.write_all("각".as_bytes()).unwrap();
    f.set_modified(std::time::UNIX_EPOCH).unwrap();
    let stale = send(&mut s, "\"prev\"");
    assert_eq!(stale["error"], CHANGED);
    assert!(stale.get("view").is_none());
}

#[test]
fn a_pin_is_kept_through_failed_comparisons_and_never_recaptured() {
    let (_dir, root) = project();
    let file = root.join("a.txt");
    fs::write(&file, "가\n").unwrap();
    let mut s = opened(&root);
    assert_eq!(send(&mut s, "\"compare\"")["error"], NO_PIN);
    let pinned = send(&mut s, r#"{"pin":"a.txt"}"#);
    assert_eq!(
        (pinned.get("error"), &pinned["pin"]),
        (None, &json!("a.txt"))
    );
    let same = send(&mut s, "\"compare\"");
    assert_eq!(
        (
            &same["view"]["diff"],
            &same["view"]["text"],
            &same["view"]["path"]
        ),
        (&json!(true), &json!(""), &json!("a.txt"))
    );
    // A comparison has no pages to turn.
    assert_eq!(send(&mut s, "\"next\"")["error"], NO_PAGE);
    assert_eq!(send(&mut s, r#"{"pin":"a.txt"}"#)["error"], PINNED);

    fs::remove_file(&file).unwrap();
    let missing = send(&mut s, "\"compare\"");
    assert_eq!(missing["error"], "파일 또는 폴더가 없습니다");
    assert_eq!(
        (missing.get("view"), &missing["pin"]),
        (None, &json!("a.txt"))
    );
    fs::write(&file, "나\n").unwrap();
    let diff = send(&mut s, "\"compare\"");
    let text = diff["view"]["text"].as_str().unwrap();
    assert!(text.starts_with("--- before\n+++ after\n") && text.contains("-가\n+나\n"));
    assert_eq!(diff["view"]["offset"], 0);

    let released = send(&mut s, "\"release\"");
    assert_eq!(
        (
            released.get("error"),
            released.get("pin"),
            released.get("view")
        ),
        (None, None, None)
    );
    assert_eq!(send(&mut s, "\"release\"")["error"], NO_PIN);

    // A root that moved since pinning cannot be compared.
    send(&mut s, r#"{"pin":"a.txt"}"#);
    fs::rename(&root, root.with_file_name("moved")).unwrap();
    let moved = send(&mut s, "\"compare\"");
    assert_eq!(
        (moved["error"].as_str(), moved.get("view")),
        (Some(PIN_CHANGED), None)
    );
}

#[test]
fn a_replaced_root_is_never_read_or_reopened() {
    let (_dir, root) = project();
    fs::write(root.join("file"), "original\n").unwrap();
    let mut s = opened(&root);
    fs::rename(&root, root.with_file_name("old")).unwrap();
    fs::create_dir(&root).unwrap();
    fs::write(root.join("file"), "replacement\n").unwrap();
    for line in [r#"{"preview":"file"}"#, r#"{"list":""}"#] {
        let out = send(&mut s, line);
        assert_eq!(
            (out["error"].as_str(), out.get("view")),
            (Some(CHANGED), None)
        );
    }
    let mut out = Vec::new();
    let again = format!("{}\n", open(&root));
    let error = s.run(&mut again.as_bytes(), &mut out).unwrap_err();
    assert_eq!((error.kind(), out.len()), (ErrorKind::InvalidData, 0));
}

#[test]
fn commands_need_one_open_and_a_bounded_terminated_known_line() {
    let (_dir, root) = project();
    let open = open(&root);
    for input in [
        "\"more\"\n".to_owned(),
        format!("{open}\n{open}\n"),
        format!("{open}\n\"more\""),
        format!("{open}\n{{\"write\":\"a.txt\"}}\n"),
        format!("{{\"open\":\"/{}\"}}\n", "a".repeat(MAX_COMMAND)),
    ] {
        let (result, _) = serve_all(&input);
        assert_eq!(
            result.unwrap_err().kind(),
            ErrorKind::InvalidData,
            "{input:.40}"
        );
    }
    let (result, out) = serve_all(&format!("{open}\n"));
    assert!(result.is_ok() && out.len() == 1);

    // A failed open reads nothing afterwards and cannot be retried.
    let (result, out) = serve_all(&format!(
        "{{\"open\":\"project\"}}\n{{\"list\":\"\"}}\n{{\"preview\":\"a\"}}\n{open}\n"
    ));
    assert_eq!(result.unwrap_err().kind(), ErrorKind::InvalidData);
    assert_eq!(out.len(), 3);
    assert_eq!(out[0]["error"], "열 수 없는 경로입니다");
    for denied in &out[1..] {
        assert_eq!(denied["error"], "파일 또는 폴더를 열 수 없습니다");
        assert_eq!((&denied["entries"], denied.get("view")), (&json!([]), None));
    }
}
