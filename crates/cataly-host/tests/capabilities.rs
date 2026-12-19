//! Static build discovery for frontends that cannot link `cataly-protocol`.
#![cfg(any(target_os = "linux", target_os = "macos"))]

use cataly_protocol::{HostLaunch, MAX_WINDOWS, OPENING_LIMIT, SESSION_CAPACITY, TURN_PAGE};
use serde_json::{Value, json};
use std::io::ErrorKind;
use std::path::Path;
use std::process::{Command, Output};

#[path = "support/host_path.rs"]
mod host_path;
use host_path::test_host;

fn host(args: &[&str]) -> Output {
    Command::new(test_host().as_os_str())
        .env_clear()
        .current_dir("/")
        .args(args)
        .output()
        .unwrap()
}

fn discovery_line(args: &[&str]) -> String {
    let out = host(args);
    assert!(out.status.success(), "{out:?}");
    assert!(out.stderr.is_empty(), "{out:?}");
    let text = String::from_utf8(out.stdout).unwrap();
    let line = text.strip_suffix('\n').unwrap();
    // One compact line of static names: no path, environment or engine detail.
    assert!(!line.contains(['\n', ' ', '/']), "{line}");
    text
}

const NULL_POLICY: &str = r#","diagnostic_policy":null"#;

fn expected_line(
    schema: u32,
    extra_limits: &str,
    engine_policy: &str,
    workspace_policy: &str,
) -> String {
    let linux = cfg!(target_os = "linux");
    let diagnostics = linux || cfg!(feature = "macos-probe");
    let local = linux || cfg!(feature = "macos-local");
    format!(
        concat!(
            r#"{{"schema":{schema},"protocol":2,"limits":{{"request":32768,"reply":196608,"text":131072,"review_files":16,"turn_limit":4{extra_limits}}},"roles":["#,
            r#"{{"argument":"files","wire":"Files","supported":true,"args":[],"optional":[],"hints":false,"standby":false{null_policy}}},"#,
            r#"{{"argument":"recovery","wire":"Recovery","supported":true,"args":["records"],"optional":[],"hints":false,"standby":false{null_policy}}},"#,
            r#"{{"argument":"engine","wire":"Engine","supported":{diagnostics},"args":["engine"],"optional":[{receipt}],"hints":false,"standby":false{engine_policy}}},"#,
            r#"{{"argument":"sessions","wire":"Sessions","supported":{diagnostics},"args":["engine"],"optional":[],"hints":{diagnostics},"standby":false{engine_policy}}},"#,
            r#"{{"argument":"workspace","wire":"Workspace","supported":{diagnostics},"args":["engine"],"optional":[],"hints":{diagnostics},"standby":false{workspace_policy}}},"#,
            r#"{{"argument":"local","wire":"Local","supported":{local},"args":["guard","engine","port","model","records"],"optional":[],"hints":{local},"standby":{linux}{null_policy}}},"#,
            r#"{{"argument":"local-history","wire":"LocalHistory","supported":{linux},"args":["guard","engine","port","model","records"],"optional":[],"hints":{linux},"standby":{linux}{null_policy}}}]}}"#,
            "\n",
        ),
        schema = schema,
        extra_limits = extra_limits,
        diagnostics = diagnostics,
        local = local,
        linux = linux,
        receipt = if linux { r#""receipt""# } else { "" },
        null_policy = if schema == 2 { NULL_POLICY } else { "" },
        engine_policy = engine_policy,
        workspace_policy = workspace_policy,
    )
}

#[test]
fn bare_discovery_preserves_schema_one_bytes() {
    assert_eq!(
        discovery_line(&["capabilities"]),
        expected_line(1, "", "", "")
    );
}

#[test]
fn schema_two_adds_only_static_limits_and_diagnostic_policies() {
    let (capacity, engine_policy, workspace_policy) = if cfg!(target_os = "linux") {
        let workspace_policy = if cfg!(feature = "linux-bundled-omp") {
            r#","diagnostic_policy":"landlock-seccomp-bundled""#
        } else {
            r#","diagnostic_policy":"landlock-seccomp""#
        };
        (
            SESSION_CAPACITY,
            r#","diagnostic_policy":"seccomp""#,
            workspace_policy,
        )
    } else if cfg!(feature = "macos-probe") {
        let policy = if cfg!(feature = "macos-bundled-omp") {
            r#","diagnostic_policy":"seatbelt-bundled""#
        } else {
            r#","diagnostic_policy":"seatbelt""#
        };
        (4, policy, policy)
    } else {
        (0, NULL_POLICY, NULL_POLICY)
    };
    let extra_limits = format!(
        r#","opening":{OPENING_LIMIT},"viewport":{TURN_PAGE},"windows":{MAX_WINDOWS},"session_capacity":{capacity}"#
    );
    assert_eq!(
        discovery_line(&["capabilities", "--schema", "2"]),
        expected_line(2, &extra_limits, engine_policy, workspace_policy)
    );
}

#[test]
fn schema_three_adds_request_decoder_tags_to_schema_two() {
    let schema_two: Value =
        serde_json::from_str(&discovery_line(&["capabilities", "--schema", "2"])).unwrap();
    let mut schema_three: Value =
        serde_json::from_str(&discovery_line(&["capabilities", "--schema", "3"])).unwrap();
    assert_eq!(schema_three["schema"], json!(3));
    let wire_tags = schema_three
        .as_object_mut()
        .unwrap()
        .remove("wire_tags")
        .unwrap();
    schema_three["schema"] = json!(2);
    assert_eq!(schema_three, schema_two);

    let tags = wire_tags.as_object().unwrap();
    for (name, variants) in [
        (
            "Request",
            &["PreviewEdit", "PrepareEdit", "InWindow", "Text"][..],
        ),
        ("ContextSource", &["Delegate"]),
        ("Fault", &["Changed"]),
        ("RecordKind", &["Apply"]),
        ("ReviewSide", &["Diff"]),
        ("SessionPhase", &["Closed"]),
        ("TextQuery", &["Utf16Range", "FindPage", "PreviousViewport"]),
        ("TextSource", &["TurnPin"]),
    ] {
        let found = tags[name].as_array().unwrap();
        for &variant in variants {
            assert!(
                found.iter().any(|tag| tag.as_str() == Some(variant)),
                "{name} missing {variant}: {found:?}"
            );
        }
    }
    assert_eq!(
        tags["HubArea"],
        json!(["hub", "work", "workers", "jobs", "stats"])
    );
    assert!(!tags.contains_key("Reply"));
    assert!(!tags.contains_key("HostRole"));
}

#[test]
fn the_launcher_refuses_every_role_and_receipt_discovery_omits() {
    let found: Value = serde_json::from_str(&discovery_line(&["capabilities"])).unwrap();
    let path = Path::new("/nonexistent/cataly");
    for role in found["roles"].as_array().unwrap() {
        let argument = role["argument"].as_str().unwrap();
        let local = |keep_history| HostLaunch::Local {
            guard: path,
            engine: path,
            port: "1",
            model: "m",
            records: path,
            keep_history,
            standby: false,
        };
        let launch = match argument {
            "files" => HostLaunch::Files,
            "recovery" => HostLaunch::Recovery { records: path },
            "engine" => HostLaunch::Engine {
                engine: path,
                receipt: None,
            },
            "sessions" => HostLaunch::Sessions { engine: path },
            "workspace" => HostLaunch::Workspace { engine: path },
            "local" => local(false),
            "local-history" => local(true),
            other => panic!("undocumented role {other}"),
        };
        // Supported roles would start a host, which is not a discovery check.
        let mut refused = Vec::new();
        if role["supported"] != json!(true) {
            refused.push(launch);
        }
        if argument == "engine" && role["optional"] == json!([]) {
            refused.push(HostLaunch::Engine {
                engine: path,
                receipt: Some(path),
            });
        }
        for launch in refused {
            // Refused before any executable, path or socket is examined.
            let kind = launch.spawn(test_host().as_ref()).err().map(|e| e.kind());
            assert_eq!(kind, Some(ErrorKind::Unsupported), "{argument}");
        }
    }
}

#[test]
fn discovery_rejects_invalid_schema_and_extra_arguments() {
    for args in [
        &["capabilities", "extra"][..],
        &["capabilities", "--schema"],
        &["capabilities", "--schema", "1"],
        &["capabilities", "--schema", "4"],
        &["capabilities", "--schema", "invalid"],
        &["capabilities", "--schema", "linux-bundled-omp"],
        &["capabilities", "--schema", "2", "extra"],
        &["capabilities", "--schema", "3", "extra"],
        &[
            "capabilities",
            "--schema",
            "2",
            "--features",
            "linux-bundled-omp",
        ],
        &["connect", "capabilities"],
    ] {
        let out = host(args);
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        assert!(out.stdout.is_empty(), "{args:?}");
    }
}
