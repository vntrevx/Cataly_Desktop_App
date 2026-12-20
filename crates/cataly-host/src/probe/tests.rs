use super::*;

pub(super) const READY: &str = r#"{"type":"ready","protocolVersion":1,"maxFrameBytes":1048576}"#;
pub(super) const STATE: &str = r#"{"type":"response","command":"get_state","success":true,"id":"probe","data":{"sessionId":"sid","isSettled":true,"isCompacting":false,"isStreaming":false,"hasPendingAsyncWork":false,"queuedMessageCount":0,"messageCount":0,"model":{"provider":"cataly-local","id":"offline"}}}"#;

// A local pipe peer, not a model. Require exactly one request and EOF before
// replying; a host that waits for the reply before closing stdin will stall.
fn peer(script: &str, budget: Duration) -> Result<(), Failure> {
    let mut command = Command::new("/bin/sh");
    command.env_clear().args(["-ec", script]);
    tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()
        .unwrap()
        .block_on(supervise::run(command, "sid", budget, None))
}

fn exchange(after: &str) -> Result<(), Failure> {
    peer(
        &format!(
            r#"
        printf '%s\n' '{READY}'
        IFS= read -r request
        test "$request" = '{{"type":"get_state","id":"probe"}}'
        if IFS= read -r another; then exit 3; fi
        printf '%s\n' '{STATE}'
        {after}
    "#
        ),
        Duration::from_secs(2),
    )
}

const SETUP_URL: &str = "http://127.0.0.1:1/0123abcd-4567-489a-8def-0123456789ab/v1";
const SETUP_COST: &str = r#"{"input":0,"output":0,"cacheRead":0,"cacheWrite":0}"#;
const FILTER_ACK: &str = r#"printf '%s\n' '{"type":"response","command":"set_event_filter","id":"set_event_filter","success":true,"data":{"events":["message_update","message_end"],"messageUpdates":"delta"}}'"#;
const PERSISTENCE: &str = r#"{"type":"notice","level":"error","source":"session-persistence"}"#;

// The effective free, tool-free offline route a confined worker reports.
fn setup_state(model: &str) -> String {
    STATE.replace(
        r#""model":{"provider":"cataly-local","id":"offline"}"#,
        &format!(r#""dumpTools":[],"model":{{"provider":"cataly-local","id":"offline",{model}}}"#),
    )
}

fn setup_model(cost: &str) -> String {
    format!(
        r#""api":"openai-completions","baseUrl":"{SETUP_URL}","supportsTools":false,"cost":{cost}"#
    )
}

// A pipe peer standing in for the Workspace trampoline and OMP. Each request
// must arrive in order, then stdin must reach EOF before `after` runs.
fn rehearse(marker: &str, state: &str, last: &str, after: &str) -> (Result<(), Failure>, Stage) {
    let script = r#"
        printf '%s\n' '@MARKER@'
        printf '%s\n' '@READY@'
        IFS= read -r request
        test "$request" = '{"type":"get_state","id":"probe"}'
        printf '%s\n' '@STATE@'
        ack() {
            IFS= read -r request
            test "$request" = "$1"
            printf '%s\n' "$2"
        }
        ack '{"type":"set_auto_retry","id":"set_auto_retry","enabled":false}' '{"type":"response","command":"set_auto_retry","id":"set_auto_retry","success":true}'
        ack '{"type":"set_cache_warming","id":"set_cache_warming","mode":"off"}' '{"type":"response","command":"set_cache_warming","id":"set_cache_warming","success":true,"data":{"mode":"off"}}'
        ack '{"type":"set_auto_compaction","id":"set_auto_compaction","enabled":false}' '{"type":"response","command":"set_auto_compaction","id":"set_auto_compaction","success":true}'
        IFS= read -r request
        test "$request" = '{"type":"set_event_filter","id":"set_event_filter","events":["message_update","message_end"],"messageUpdates":"delta"}'
        @LAST@
        if IFS= read -r extra || [ -n "$extra" ]; then exit 5; fi
        @AFTER@
    "#
    .replace("@MARKER@", marker)
    .replace("@READY@", READY)
    .replace("@STATE@", state)
    .replace("@LAST@", last)
    .replace("@AFTER@", after);
    let mut command = Command::new("/bin/sh");
    command.env_clear().args(["-ec", &script]);
    let route = crate::rpc::LocalRoute {
        model: crate::rpc::MODEL,
        base_url: SETUP_URL,
        history: None,
        prior_messages: 0,
        draft: false,
    };
    let mut stage = Stage::Prepare;
    let result = tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()
        .unwrap()
        .block_on(setup::rehearsal(
            command,
            "sid",
            route,
            Duration::from_secs(2),
            &mut stage,
        ));
    (result, stage)
}

fn evidence((result, stage): (Result<(), Failure>, Stage)) -> Result<(), (Fault, &'static str)> {
    result.map_err(|failure| stage.evidence(failure.fault()))
}

#[test]
fn setup_rehearsal_acknowledges_all_settings_then_confirms_exit() {
    let state = setup_state(&setup_model(SETUP_COST));
    assert_eq!(
        evidence(rehearse("confined", &state, FILTER_ACK, "")),
        Ok(())
    );
    let reordered = FILTER_ACK
        .replace(
            r#"["message_update","message_end"]"#,
            r#"["message_end","message_update"]"#,
        )
        .replace(r#"{"type":"response""#, r#"  { "type" : "response""#);
    let spaced = state.replace(r#""dumpTools":[]"#, r#""dumpTools":[ ]"#);
    assert_eq!(
        evidence(rehearse("confined", &spaced, &reordered, "")),
        Ok(())
    );
    let full = FILTER_ACK.replace("\"delta\"", "\"full\"");
    assert_eq!(
        evidence(rehearse("confined", &state, &full, "")),
        Err((Fault::Protocol, "setup"))
    );
    let incomplete = FILTER_ACK.replace("message_update", "message_end");
    assert_eq!(
        evidence(rehearse("confined", &state, &incomplete, "")),
        Err((Fault::Protocol, "setup"))
    );
    let idle = r#"printf '%s\n' '{"type":"session_settled"}'"#;
    assert_eq!(
        evidence(rehearse("confined", &state, FILTER_ACK, idle)),
        Ok(())
    );
}

#[test]
fn setup_rehearsal_reports_the_failing_stage() {
    let state = setup_state(&setup_model(SETUP_COST));
    let late = |after: &str| evidence(rehearse("confined", &state, FILTER_ACK, after));
    assert_eq!(
        evidence(rehearse("unconfined", &state, FILTER_ACK, "")),
        Err((Fault::Isolation, "confinement"))
    );
    assert_eq!(
        evidence(rehearse("confined", &state, "exit 0", "")),
        Err((Fault::Protocol, "setup"))
    );
    assert_eq!(
        late(&format!("printf '%s\\n' '{PERSISTENCE}'")),
        Err((Fault::Storage, "shutdown"))
    );
    assert_eq!(
        late(&format!("printf '%s\\n' '{state}'")),
        Err((Fault::Protocol, "shutdown"))
    );
    assert_eq!(late("printf '{'"), Err((Fault::Protocol, "shutdown")));
    assert_eq!(late("exit 13"), Err((Fault::Exited, "shutdown")));
    assert_eq!(
        late("exec /bin/sleep 5"),
        Err((Fault::Deadline, "shutdown"))
    );
}

#[test]
fn setup_rehearsal_refuses_any_priced_tooled_or_redirected_route() {
    let zeros = setup_model(SETUP_COST);
    for model in [
        setup_model(r#"{"input":0,"output":0,"cacheRead":0,"cacheWrite":1e-4096}"#),
        setup_model(r#"{"input":-0,"output":0,"cacheRead":0,"cacheWrite":0}"#),
        setup_model(r#"{"input":0,"output":0,"cacheRead":0}"#),
        zeros.replace(r#""supportsTools":false"#, r#""supportsTools":true"#),
        zeros.replace(SETUP_URL, "http://127.0.0.1:1/v1"),
        zeros.replace("openai-completions", "openai-responses"),
    ] {
        let state = setup_state(&model);
        assert_eq!(
            evidence(rehearse("confined", &state, FILTER_ACK, "")),
            Err((Fault::Protocol, "state")),
            "{model}"
        );
    }
    for tools in [r#"[{"name":"write"}]"#, "null", "[null]", "{}"] {
        let tooled =
            setup_state(&zeros).replace(r#""dumpTools":[]"#, &format!(r#""dumpTools":{tools}"#));
        assert_eq!(
            evidence(rehearse("confined", &tooled, FILTER_ACK, "")),
            Err((Fault::Protocol, "state")),
            "{tools}"
        );
    }
}

#[test]
fn local_profile_has_exact_fields_and_fixed_loopback() {
    let (bytes, base_url) = setup::profile(32451, "nonce", "Local-1.2_Q4:latest", false);
    assert_eq!(base_url, "http://127.0.0.1:32451/nonce/v1");
    let profile: serde_json::Value = serde_json::from_slice(&bytes).expect("valid JSON profile");
    assert_eq!(
        profile,
        serde_json::json!({
            "providers": {
                "cataly-local": {
                    "auth": "none",
                    "baseUrl": "http://127.0.0.1:32451/nonce/v1",
                    "models": [{
                        "api": "openai-completions",
                        "id": "Local-1.2_Q4:latest",
                        "name": "Local",
                        "reasoning": false,
                        "supportsTools": false,
                        "input": ["text"],
                        "contextWindow": 32768,
                        "maxTokens": 4096
                    }]
                }
            }
        })
    );
}

#[test]
fn one_shot_stage_prefers_unconfirmed_cleanup() {
    for (stage, name) in [
        (Stage::Prepare, "prepare"),
        (Stage::Confinement, "confinement"),
        (Stage::Ready, "ready"),
        (Stage::State, "state"),
        (Stage::Setup, "setup"),
        (Stage::Shutdown, "shutdown"),
    ] {
        assert_eq!(stage.evidence(Fault::Deadline), (Fault::Deadline, name));
        assert_eq!(
            stage.evidence(Failure::Cleanup.fault()),
            (Fault::Cleanup, "cleanup")
        );
    }
}

#[test]
fn drain_after_stdin_close_includes_late_errors_and_exit_status() {
    assert_eq!(exchange("/usr/bin/head -c 131072 /dev/zero >&2"), Ok(()));
    assert_eq!(exchange("exit 13"), Err(Failure::Exit));
    assert_eq!(exchange("printf '{'"), Err(Failure::Truncated));
    assert_eq!(exchange(&format!("echo '{STATE}'")), Err(Failure::Protocol));
    assert_eq!(
        exchange(r#"echo '{"type":"notice","level":"error","source":"session-persistence"}'"#),
        Err(Failure::Storage)
    );
}

#[test]
fn only_the_requested_empty_ephemeral_session_is_verified() {
    use crate::rpc::{Expected, Signal, decode};
    for invalid in [
        STATE.replace("sid", "other"),
        STATE.replace("probe", "stale"),
        STATE.replace("get_state", "abort_bash"),
        STATE.replace("cataly-local", "other"),
        STATE.replace("\"messageCount\":0", "\"messageCount\":1"),
        STATE.replace("\"queuedMessageCount\":0", "\"queuedMessageCount\":1"),
        STATE.replace("\"isSettled\":true,", ""),
        STATE.replace("\"isSettled\":true", "\"isSettled\":false"),
        STATE.replace("\"isStreaming\":false", "\"isStreaming\":true"),
        STATE.replace(
            "\"hasPendingAsyncWork\":false",
            "\"hasPendingAsyncWork\":true",
        ),
        STATE.replace("\"isCompacting\":false", "\"isCompacting\":null"),
        STATE.replace("\"sessionId\"", "\"sessionFile\":\"saved\",\"sessionId\""),
    ] {
        assert!(
            !matches!(
                decode(invalid.as_bytes(), "sid", Expected::Probe("probe")),
                Ok(Signal::Session)
            ),
            "{invalid}"
        );
    }
}

#[test]
fn missing_ready_and_unterminated_oversized_frames_stop_the_probe() {
    assert_eq!(
        peer("exit 0", Duration::from_secs(1)),
        Err(Failure::Protocol)
    );
    assert_eq!(
        peer("/usr/bin/head -c 1048576 /dev/zero", Duration::from_secs(2)),
        Err(Failure::Oversize)
    );
}

#[test]
fn deadline_also_covers_the_last_pipe_holder_and_process_exit() {
    let budget = Duration::from_millis(250);
    // Keep stdout open after the leader exits, then test the opposite case.
    assert_eq!(
        peer("/bin/sleep 5 & exit 0", budget),
        Err(Failure::Deadline)
    );
    let script =
        format!("echo '{READY}'; read -r req; echo '{STATE}'; exec 1>&-; exec /bin/sleep 5");
    assert_eq!(peer(&script, budget), Err(Failure::Deadline));
}

#[test]
fn cancellation_requires_both_replies_and_a_clean_drain() {
    use cataly_core::{CancelCheck, Outcome};
    use std::time::Instant;

    let session = "0123abcd-4567-489a-8def-0123456789ab";
    let state = STATE.replace("sid", session);
    let trace = include_str!("../../tests/fixtures/cancel.jsonl");
    let mut replies = trace.lines().rev();
    let bash = replies.next().unwrap();
    let abort = replies.next().unwrap();
    let storage = r#"{"type":"notice","level":"error","source":"session-persistence"}"#;

    let run = |state: &str, requests: &str, replies: &str| {
        let script = format!(
            r#"
            printf '%s\n' '{READY}'
            IFS= read -r req
            test "$req" = '{{"type":"get_state","id":"probe"}}'
            printf '%s\n' '{state}'
            {requests}
            if IFS= read -r extra || [ -n "$extra" ]; then exit 5; fi
            {replies}
            "#
        );
        let mut command = Command::new("/bin/sh");
        command.env_clear().args(["-ec", &script]);
        let now = Instant::now();
        let mut check = CancelCheck::new(session, "0123abcd", now + Duration::from_secs(10));
        assert!(check.decide("RUN-ONCE 0123abcd", now));
        let (channel, _controller) = std::os::unix::net::UnixStream::pair().unwrap();
        let mut review = Review {
            check,
            channel: channel.into(),
            receipt: None,
        };
        let result = tokio::runtime::Builder::new_current_thread()
            .enable_io()
            .enable_time()
            .build()
            .unwrap()
            .block_on(supervise::run(
                command,
                session,
                Duration::from_secs(2),
                Some(&mut review),
            ));
        (result, review.check)
    };
    let exchange = |replies: &str| {
        run(
            &state,
            r#"
            IFS= read -r job
            IFS= read -r cancel
            test "$job" = '{"type":"bash","id":"job","command":"sleep 2"}'
            test "$cancel" = '{"type":"abort_bash","id":"cancel"}'
            "#,
            replies,
        )
    };
    let lines = |frames: &[&str]| format!("printf '%s\\n' '{}'", frames.join("' '"));

    for frames in [[abort, bash], [bash, abort]] {
        let (result, check) = exchange(&lines(&frames));
        assert!(result.is_ok());
        assert!(check.verified());
        assert!(matches!(check.snapshot().outcome, Outcome::Cancelled));
    }

    let (result, check) = exchange(&lines(&[abort]));
    assert!(result.is_err());
    assert!(check.started());
    assert!(check.snapshot().outcome == Outcome::Unknown);
    assert!(!check.verified());

    let completed = bash
        .replace(r#""cancelled":true"#, r#""cancelled":false,"exitCode":0"#)
        .replace(r#"[cancelled]\n"#, "");
    let (_, check) = exchange(&lines(&[&completed, abort]));
    assert!(matches!(check.snapshot().outcome, Outcome::Succeeded));
    assert!(!check.verified());

    let (_, check) = exchange(&lines(&[bash]));
    assert!(matches!(check.snapshot().outcome, Outcome::Cancelled));
    assert!(!check.verified());

    let (result, check) = exchange(&lines(&[abort, bash, bash]));
    assert!(result.is_err());
    assert!(check.snapshot().outcome == Outcome::Unknown);
    assert!(!check.verified());

    for frames in [[storage, abort, bash], [bash, storage, abort]] {
        let (result, check) = exchange(&lines(&frames));
        assert_eq!(result, Err(Failure::Storage));
        assert!(matches!(
            diagnostic_reply(result, Some(&check)),
            Reply::Incomplete {
                outcome: wire::CommandOutcome::Cancelled,
                storage_failed: true,
                cleanup_failed: false
            }
        ));
        assert!(matches!(
            diagnostic_reply(Err(Failure::Cleanup), Some(&check)),
            Reply::Incomplete {
                outcome: wire::CommandOutcome::Cancelled,
                storage_failed: true,
                cleanup_failed: true
            }
        ));
    }

    let wrong_id = abort.replace(r#""id":"cancel""#, r#""id":"other""#);
    let partial = format!(
        "{}\nprintf '%s' '{}'",
        lines(&[abort]),
        &bash[..bash.len() - 1]
    );
    for replies in [
        lines(&[bash, &wrong_id]),
        partial,
        lines(&[abort, bash, storage]),
    ] {
        let (result, check) = exchange(&replies);
        assert!(result.is_err(), "{replies}");
        assert!(!check.verified(), "{replies}");
    }

    let stale = STATE.replace("sid", "fedcba98-7654-4321-8fed-cba987654321");
    let (result, mut check) = run(&stale, "", "");
    assert!(result.is_err());
    assert!(!check.started());
    assert!(!check.begin(session, Instant::now()));
}

#[test]
fn withdrawn_or_disconnected_terminal_revokes_the_pending_grant() {
    use std::io::Write;
    use std::time::Instant;
    let session = "0123abcd-4567-489a-8def-0123456789ab";
    enum Withdrawal {
        Input,
        Shutdown,
        Eof,
    }
    for withdrawal in [Withdrawal::Input, Withdrawal::Shutdown, Withdrawal::Eof] {
        let (mut channel, mut sender) = std::os::unix::net::UnixStream::pair().unwrap();
        let now = Instant::now();
        let mut check =
            cataly_core::CancelCheck::new(session, "0123abcd", now + Duration::from_secs(10));
        assert!(check.decide("RUN-ONCE 0123abcd", now));
        match withdrawal {
            Withdrawal::Input => sender.write_all(b"deny\n").unwrap(),
            // Connection::drop explicitly shuts down even if another process
            // is between fork and exec with an inherited copy of this fd.
            Withdrawal::Shutdown => sender.shutdown(std::net::Shutdown::Both).unwrap(),
            Withdrawal::Eof => {
                use std::io::Read;
                drop(sender);
                // A raw close isn't a disconnect until the last fd closes.
                // Prove EOF, not elapsed time, before testing the pending grant.
                channel
                    .set_read_timeout(Some(Duration::from_secs(1)))
                    .unwrap();
                assert_eq!(channel.read(&mut [0]).unwrap(), 0);
            }
        }
        let mut review = Review {
            check,
            channel: channel.into(),
            receipt: None,
        };
        assert!(!review.begin(session));
        assert!(!review.check.started());
        assert!(!review.check.begin(session, now));
    }
}
