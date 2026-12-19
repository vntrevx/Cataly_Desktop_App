//! Turn setup shared by live local turns and the one-shot setup rehearsal.
//!
//! The rehearsal launches the current Workspace worker against a synthetic,
//! unreachable `127.0.0.1:1` route in an empty private profile. It verifies
//! the effective tool-free, zero-cost model, acknowledges every turn setting,
//! then closes stdin. It never sends a prompt and never contacts a provider.

use super::{Failure, PROBE_BUDGET, Stage, TEMP_ROOT, session_id, supervise, workspace_home};
use crate::rpc::{self, Expected, Signal};
use cataly_protocol::Fault;
use serde_json::json;
use std::path::Path;
use std::time::Duration;
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time::{Instant, timeout_at};

pub(super) const MAX_TOKENS: u32 = 4096;

// OMP can treat repeated visible text as a thinking loop and request another
// generation. Preserve the reply verbatim without disabling reasoning checks.
pub(super) const LOCAL_CONFIG: &str = "shellPath: /bin/sh
bash:
  direnv: 'off'
retry:
  enabled: false
  maxRetries: 0
  modelFallback: false
codexResets:
  autoRedeem5h: 'no'
  autoRedeemWeekly: 'no'
  expirySalvage: false
claudeResets:
  autoRedeem5h: 'no'
  autoRedeemWeekly: 'no'
  autoRedeemFable: 'no'
tools:
  approval:
    write: prompt
model:
  loopGuard:
    checkAssistantContent: false
composer:
  predictions: false
recap:
  enabled: false
providers:
  cacheWarming: 'off'
";

/// The single-model `models.yml` and its exact base URL.
pub(super) fn profile(relay_port: u16, nonce: &str, model: &str, draft: bool) -> (Vec<u8>, String) {
    let base_url = format!("http://127.0.0.1:{relay_port}/{nonce}/v1");
    // Only this model speaks chat completions. Declaring the API on
    // the provider makes OMP fingerprint the relay with seven GETs.
    let profile = serde_json::to_vec(&json!({
        "providers": {
            "cataly-local": {
                "auth": "none",
                "baseUrl": base_url,
                "models": [{
                    "api": "openai-completions",
                    "id": model,
                    "name": "Local",
                    "reasoning": false,
                    "supportsTools": draft,
                    "input": ["text"],
                    "contextWindow": 32768,
                    "maxTokens": MAX_TOKENS
                }]
            }
        }
    }))
    .expect("local endpoint profile serializes to JSON");
    (profile, base_url)
}

/// Ready, then the strict effective route, then the four setting acks.
/// The caller owns the absolute deadline and the confinement marker.
pub(super) async fn negotiate(
    reader: &mut BufReader<ChildStdout>,
    line: &mut Vec<u8>,
    stdin: &mut ChildStdin,
    session: &str,
    route: rpc::LocalRoute<'_>,
    deadline: Instant,
    stage: &mut Stage,
) -> Result<(), Failure> {
    let draft = route.draft;
    let expected = || Expected::LocalModel(route);
    *stage = Stage::Ready;
    if !supervise::read_frame(reader, line).await?
        || !matches!(rpc::decode(line, session, expected()), Ok(Signal::Ready))
    {
        return Err(Failure::Protocol);
    }
    *stage = Stage::State;
    let filter: &[u8] = if draft {
        b"{\"type\":\"set_event_filter\",\"id\":\"set_event_filter\",\"events\":[\"message_end\",\"tool_execution_start\",\"tool_execution_end\"],\"messageUpdates\":\"delta\"}\n"
    } else {
        b"{\"type\":\"set_event_filter\",\"id\":\"set_event_filter\",\"events\":[\"message_update\",\"message_end\"],\"messageUpdates\":\"delta\"}\n"
    };
    for (id, command) in [
        ("probe", rpc::GET_STATE),
        ("set_auto_retry", b"{\"type\":\"set_auto_retry\",\"id\":\"set_auto_retry\",\"enabled\":false}\n"),
        ("set_cache_warming", b"{\"type\":\"set_cache_warming\",\"id\":\"set_cache_warming\",\"mode\":\"off\"}\n"),
        ("set_auto_compaction", b"{\"type\":\"set_auto_compaction\",\"id\":\"set_auto_compaction\",\"enabled\":false}\n"),
        ("set_event_filter", filter),
    ] {
        let state = id == "probe";
        if !state {
            *stage = Stage::Setup;
        }
        stdin.write_all(command).await.map_err(|_| Failure::Io)?;
        loop {
            if Instant::now() >= deadline {
                return Err(Failure::Deadline);
            }
            line.clear();
            if !supervise::read_frame(reader, line).await? {
                return Err(Failure::Protocol);
            }
            let signal = if state {
                rpc::decode(line, session, expected())
            } else {
                match rpc::ack(line, id, id) {
                    Ok(rpc::Received::Response(data)) if configured(data, id, draft) => break,
                    Ok(rpc::Received::Event(signal)) => Ok(signal),
                    _ => return Err(Failure::Protocol),
                }
            };
            match signal {
                Ok(Signal::Ignore) => continue,
                Ok(Signal::StorageFailed) => return Err(Failure::Storage),
                Ok(Signal::Session) if state => break,
                Err(()) if state && route.history.is_some() && empty_advisor_reset(line) => continue,
                _ => return Err(Failure::Protocol),
            }
        }
    }
    Ok(())
}

// Saved sessions can announce an empty advisor reset before get_state.
// Ignore JSON whitespace, never an amount, a duplicate key or another field.
fn empty_advisor_reset(line: &[u8]) -> bool {
    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Reset<'a> {
        r#type: &'a str,
    }
    line.trim_ascii_start().starts_with(b"{")
        && serde_json::from_slice::<Reset>(line)
            .is_ok_and(|event| event.r#type == "advisor_cost_changed")
}

fn configured(data: Option<&serde_json::value::RawValue>, id: &str, draft: bool) -> bool {
    #[derive(serde::Deserialize)]
    struct Warming<'a> {
        mode: &'a str,
    }
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Filter<'a> {
        #[serde(borrow)]
        events: &'a serde_json::value::RawValue,
        message_updates: &'a str,
    }
    if matches!(id, "set_auto_retry" | "set_auto_compaction") {
        return data.is_none();
    }
    let Some(data) = data.map(|d| d.get()).filter(|s| s.starts_with('{')) else {
        return false;
    };
    match id {
        "set_cache_warming" => serde_json::from_str::<Warming>(data).is_ok_and(|d| d.mode == "off"),
        "set_event_filter" => serde_json::from_str::<Filter>(data).is_ok_and(|d| {
            d.message_updates == "delta"
                && if draft {
                    serde_json::from_str::<[&str; 3]>(d.events.get()).is_ok_and(|v| {
                        // This is a subscription set, not a delivery sequence.
                        ["message_end", "tool_execution_start", "tool_execution_end"]
                            .iter()
                            .all(|event| v.contains(event))
                    })
                } else {
                    serde_json::from_str::<[&str; 2]>(d.events.get())
                        .is_ok_and(|v| v.contains(&"message_update") && v.contains(&"message_end"))
                }
        }),
        _ => false,
    }
}

/// One rehearsal: never a prompt, provider request, retry or fallback.
pub(crate) fn check(engine: &Path) -> Result<(), (Fault, &'static str)> {
    let mut stage = Stage::Prepare;
    rehearse(engine, &mut stage).map_err(|fault| stage.evidence(fault))
}

fn rehearse(engine: &Path, stage: &mut Stage) -> Result<(), Fault> {
    if !engine.is_absolute() {
        return Err(Fault::InvalidPath);
    }
    // The Linux trampoline would only report a missing engine as an absent
    // confinement marker. Darwin's launcher preflights the engine itself.
    #[cfg(target_os = "linux")]
    match engine.metadata() {
        Ok(meta) if meta.is_file() => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Err(Fault::Missing),
        _ => return Err(Fault::InvalidPath),
    }
    let session = session_id().map_err(|_| Fault::Unavailable)?;
    let nonce = session_id().map_err(|_| Fault::Unavailable)?;
    // Port 1 is never a listener here, and Workspace confinement denies
    // every new socket regardless. The UUID segment is fresh per rehearsal.
    let offline = rpc::MODEL.split_once('/').map_or(rpc::MODEL, |(_, id)| id);
    let (models, base_url) = profile(1, &nonce, offline, false);
    let home = workspace_home(TEMP_ROOT, Some((LOCAL_CONFIG, &models))).map_err(Failure::fault)?;
    let result = launch(engine, home.path(), &session, &base_url, stage);
    home.close().map_err(|_| Fault::Cleanup).and(result)
}

fn launch(
    engine: &Path,
    home: &Path,
    session: &str,
    base_url: &str,
    stage: &mut Stage,
) -> Result<(), Fault> {
    let command =
        super::sessions::worker_command(engine, home, session, true).map_err(Failure::fault)?;
    // After the launcher's engine preflight, before any runtime or spawn,
    // as for OpenSession: an absent engine is never reported as pressure.
    super::sessions::admit_one()?;
    let route = rpc::LocalRoute {
        model: rpc::MODEL,
        base_url,
        history: None,
        prior_messages: 0,
        draft: false,
    };
    super::one_shot(rehearsal(command, session, route, PROBE_BUDGET, stage)).map_err(Failure::fault)
}

/// Spawn through to confirmed exit under one absolute budget. Any failure
/// kills the worker's process group before returning.
pub(super) async fn rehearsal(
    command: Command,
    session: &str,
    route: rpc::LocalRoute<'_>,
    budget: Duration,
    stage: &mut Stage,
) -> Result<(), Failure> {
    let deadline = Instant::now()
        .checked_add(budget)
        .ok_or(Failure::Deadline)?;
    *stage = Stage::Confinement;
    let mut child = supervise::piped(command)
        .spawn()
        .map_err(|_| Failure::Spawn)?;
    let result = timeout_at(
        deadline,
        exchange(&mut child, session, route, deadline, stage),
    )
    .await
    .unwrap_or(Err(Failure::Deadline));
    if result.is_err() {
        supervise::cleanup(&mut child).await?;
    }
    result
}

async fn exchange(
    child: &mut Child,
    session: &str,
    route: rpc::LocalRoute<'_>,
    deadline: Instant,
    stage: &mut Stage,
) -> Result<(), Failure> {
    let (Some(mut stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
        return Err(Failure::Spawn);
    };
    let mut reader = BufReader::new(stdout);
    supervise::expect_marker(&mut reader, super::sessions::CONFINED).await?;
    let mut line = Vec::new();
    negotiate(
        &mut reader,
        &mut line,
        &mut stdin,
        session,
        route,
        deadline,
        stage,
    )
    .await?;
    *stage = Stage::Shutdown;
    drop(stdin);
    // Only unsolicited idle events may follow the final ack. A late
    // response, persistence error or partial frame fails the rehearsal.
    loop {
        if Instant::now() >= deadline {
            return Err(Failure::Deadline);
        }
        line.clear();
        if !supervise::read_frame(&mut reader, &mut line).await? {
            break;
        }
        match rpc::decode(&line, session, Expected::LocalModel(route)) {
            Ok(Signal::Ignore) => {}
            Ok(Signal::StorageFailed) => return Err(Failure::Storage),
            _ => return Err(Failure::Protocol),
        }
    }
    supervise::wait_success(child, deadline).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reset_must_be_empty_regardless_of_formatting() {
        assert!(empty_advisor_reset(
            b" { \"type\" : \"advisor_cost_changed\" }\r\n"
        ));
        for json in [
            r#"{"type":"advisor_cost_changed","cost":0}"#,
            r#"{"type":"advisor_cost_changed","type":"advisor_cost_changed"}"#,
            r#"["advisor_cost_changed"]"#,
            r#"{"type":"session_settled"}"#,
        ] {
            assert!(!empty_advisor_reset(json.as_bytes()));
        }
    }

    #[test]
    fn subscriptions_accept_permutations_but_not_replacements() {
        let ack = |events: &[&str], draft| {
            let data = json!({"messageUpdates":"delta","events":events}).to_string();
            configured(
                Some(serde_json::from_str(&data).unwrap()),
                "set_event_filter",
                draft,
            )
        };
        let draft = ["tool_execution_end", "message_end", "tool_execution_start"];
        assert!(ack(&draft, true));
        assert!(!ack(&draft, false));
        assert!(!ack(
            &["message_end", "tool_execution_end", "tool_execution_end"],
            true
        ));
        assert!(!ack(&["message_end", "message_end"], false));
        assert!(!ack(&["message_end", "message_update", "extra"], false));
    }
}
