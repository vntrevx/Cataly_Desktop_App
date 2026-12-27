#![cfg(any(target_os = "linux", target_os = "macos"))]

use std::fs;
use std::io::Write;
use std::process::{Command, Stdio};

#[test]
fn desktop_reader_serves_files_but_rejects_engine_launches() {
    let reader = env!("CARGO_BIN_EXE_cataly-tern");
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().canonicalize().unwrap();
    fs::write(dir.join("note.txt"), "검토\r\n").unwrap();
    let mut child = Command::new(reader)
        .arg("files")
        .env_clear()
        .current_dir("/")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    {
        let mut input = child.stdin.take().unwrap();
        writeln!(input, "{}", serde_json::json!({"open": dir})).unwrap();
        writeln!(input, r#"{{"preview":"note.txt"}}"#).unwrap();
    }
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success());
    let output = String::from_utf8(result.stdout).unwrap();
    let mut lines = output
        .lines()
        .map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap());
    assert_eq!(
        lines.next().unwrap()["entries"],
        serde_json::json!([{"name": "note.txt", "directory": false}])
    );
    assert_eq!(lines.next().unwrap()["view"]["text"], "검토\r\n");
    assert!(lines.next().is_none());

    // Only the single argument `files` is valid, never an old socket role
    // or a project root supplied by the launcher.
    let path = dir.to_str().unwrap();
    for args in [
        &[][..],
        &["files", path],
        &["connect", "files"],
        &["connect", "recovery", path],
        &["connect", "engine", "/bin/false"],
        &["connect", "sessions", "/bin/false"],
        &["connect", "workspace", "/bin/false"],
        &[
            "connect",
            "local",
            "/bin/false",
            "/bin/false",
            "11434",
            "synthetic",
            path,
        ],
        &[
            "connect",
            "local-history",
            "/bin/false",
            "/bin/false",
            "11434",
            "synthetic",
            path,
        ],
    ] {
        let rejected = Command::new(reader)
            .args(args)
            .env_clear()
            .output()
            .unwrap();
        assert_eq!(rejected.status.code(), Some(2), "{args:?}");
        assert!(rejected.stdout.is_empty(), "{args:?}");
    }
}
