//! The one owner of OMP RPC requests, and of the control fields decoded
//! from replies. The SDK's RpcResponse owns a Value tree, including the
//! entire tool output.
use std::borrow::Cow;

use cataly_core::Outcome;
use serde::de::IgnoredAny;
use serde::{Deserialize, Deserializer};
use serde_json::value::RawValue;

// Fixed requests are static frames; dynamic fields go through serde.
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) const GET_STATE: &[u8] = b"{\"type\":\"get_state\",\"id\":\"probe\"}\n";
// A turn setter's id repeats its command name, so one literal names both
// the frame and the acknowledgement it expects.
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
macro_rules! setter {
    ($command:literal, $fields:literal) => {
        (
            $command,
            concat!(
                "{\"type\":\"",
                $command,
                "\",\"id\":\"",
                $command,
                "\",",
                $fields,
                "}\n"
            )
            .as_bytes(),
        )
    };
}
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) const AUTO_RETRY_OFF: (&str, &[u8]) = setter!("set_auto_retry", "\"enabled\":false");
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) const CACHE_WARMING_OFF: (&str, &[u8]) =
    setter!("set_cache_warming", "\"mode\":\"off\"");
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) const AUTO_COMPACTION_OFF: (&str, &[u8]) =
    setter!("set_auto_compaction", "\"enabled\":false");
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) const ANSWER_EVENTS: (&str, &[u8]) = setter!(
    "set_event_filter",
    "\"events\":[\"message_update\",\"message_end\"],\"messageUpdates\":\"delta\""
);
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) const DRAFT_EVENTS: (&str, &[u8]) = setter!(
    "set_event_filter",
    "\"events\":[\"message_end\",\"tool_execution_start\",\"tool_execution_end\"],\"messageUpdates\":\"delta\""
);
// Only the diagnostic can dispatch this fixed pair. No user text enters it.
#[cfg(target_os = "linux")]
pub(crate) const CANCEL_PAIR: &[u8] = b"{\"type\":\"bash\",\"id\":\"job\",\"command\":\"sleep 2\"}\n{\"type\":\"abort_bash\",\"id\":\"cancel\"}\n";
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) const MODEL: &str = "cataly-local/offline";
// A live resume asks once which entries OMP appended to the staged copy.
// Distinct from every command name and from all other request ids.
#[cfg(target_os = "linux")]
const ENTRIES: &str = "activation";

#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
#[derive(serde::Serialize)]
struct Request<'a> {
    r#type: &'static str,
    id: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    since: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<&'a str>,
}

/// One request line appended to the caller's buffer.
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
fn line(out: &mut Vec<u8>, request: &Request<'_>) -> serde_json::Result<()> {
    serde_json::to_writer(&mut *out, request)?;
    out.push(b'\n');
    Ok(())
}

#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) fn get_state(out: &mut Vec<u8>, id: &str) -> serde_json::Result<()> {
    line(
        out,
        &Request {
            r#type: "get_state",
            id,
            since: None,
            message: None,
        },
    )
}

/// The resume preflight: entries appended since the durable tip.
#[cfg(target_os = "linux")]
pub(crate) fn get_entries(out: &mut Vec<u8>, since: &str) -> serde_json::Result<()> {
    line(
        out,
        &Request {
            r#type: "get_entries",
            id: ENTRIES,
            since: Some(since),
            message: None,
        },
    )
}

/// The only request that carries user text, as its own frame.
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-local")))]
pub(crate) fn prompt(id: &str, message: &str) -> serde_json::Result<Vec<u8>> {
    let mut request = serde_json::to_vec(&Request {
        r#type: "prompt",
        id,
        since: None,
        message: Some(message),
    })?;
    request.push(b'\n');
    Ok(request)
}

#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
#[derive(Clone, Copy)]
pub(crate) struct LocalRoute<'a> {
    pub model: &'a str,
    pub base_url: &'a str,
    pub history: Option<&'a std::path::Path>,
    pub prior_messages: usize,
    pub draft: bool,
}

pub(crate) enum Expected<'a> {
    Replay(&'a str),
    #[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
    Probe(&'a str),
    #[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
    LocalModel(LocalRoute<'a>),
    #[cfg(target_os = "linux")]
    Cancellation,
}

pub(crate) enum Signal {
    Ready,
    Session,
    #[cfg(target_os = "linux")]
    AbortReply(bool),
    Finished(Outcome),
    Unresolved,
    StorageFailed,
    Ignore,
}

#[derive(Deserialize)]
struct Text<'a>(#[serde(borrow)] Cow<'a, str>);

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Frame<'a> {
    #[serde(rename = "type", borrow)]
    kind: Cow<'a, str>,
    #[serde(default, borrow, deserialize_with = "present")]
    id: Option<Text<'a>>,
    #[serde(default, borrow, deserialize_with = "present")]
    command: Option<Text<'a>>,
    #[serde(default, deserialize_with = "present")]
    success: Option<bool>,
    #[serde(borrow)]
    data: Option<&'a RawValue>,
    #[serde(default, deserialize_with = "present")]
    protocol_version: Option<u64>,
    #[serde(default, deserialize_with = "present")]
    max_frame_bytes: Option<u64>,
    #[serde(default, borrow, deserialize_with = "present")]
    source: Option<Text<'a>>,
    #[serde(default, borrow, deserialize_with = "present")]
    level: Option<Text<'a>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StateData<'a> {
    #[serde(borrow)]
    session_id: Cow<'a, str>,
}

#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ProbeData<'a> {
    #[serde(borrow)]
    session_id: Cow<'a, str>,
    is_settled: bool,
    is_compacting: bool,
    is_streaming: bool,
    has_pending_async_work: bool,
    queued_message_count: u64,
    message_count: usize,
    #[serde(default, borrow, deserialize_with = "present")]
    dump_tools: Option<&'a RawValue>,
    #[serde(default, borrow, deserialize_with = "present")]
    session_file: Option<Text<'a>>,
    #[serde(borrow)]
    model: &'a RawValue,
}

#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
#[derive(Deserialize)]
struct ModelData<'a> {
    #[serde(borrow)]
    provider: Cow<'a, str>,
    #[serde(borrow)]
    id: Cow<'a, str>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BashData<'a> {
    cancelled: bool,
    truncated: bool,
    #[serde(default)]
    timed_out: bool,
    #[serde(default)]
    output_incomplete: bool,
    #[serde(default, deserialize_with = "present")]
    exit_code: Option<i64>,
    #[serde(default)]
    background_jobs: Vec<IgnoredAny>, // zero-sized entries, no job payload allocation
    #[serde(borrow)]
    output: &'a RawValue,
}

/// Unsolicited events can arrive while any command is pending. They never
/// supply data for the pending command.
pub(crate) enum Received<T> {
    Response(T),
    Event(Signal),
}

fn incoming(line: &[u8]) -> Result<Received<Frame<'_>>, ()> {
    let line = std::str::from_utf8(line).map_err(|_| ())?;
    let frame: Frame<'_> = decode_object(line.trim_start_matches([' ', '\t', '\r']))?;
    let signal = match frame.kind.as_ref() {
        "response" => return Ok(Received::Response(frame)),
        "ready"
            if frame.protocol_version == Some(1)
                && frame.max_frame_bytes == Some(super::MAX_FRAME_BYTES) =>
        {
            Signal::Ready
        }
        "notice"
            if frame.source.is_some_and(|s| s.0 == "session-persistence")
                && frame.level.is_some_and(|s| s.0 == "error") =>
        {
            Signal::StorageFailed
        }
        "available_commands_update" | "session_settled" => Signal::Ignore,
        _ => return Err(()),
    };
    Ok(Received::Event(signal))
}

pub(crate) fn decode(line: &[u8], session: &str, expected: Expected<'_>) -> Result<Signal, ()> {
    match incoming(line)? {
        Received::Response(frame) => decode_response(&frame, session, expected),
        Received::Event(signal) => Ok(signal),
    }
}

/// Setters and the resume preflight require a successful, correlated reply.
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) fn ack<'a>(
    line: &'a [u8],
    command: &str,
    id: &str,
) -> Result<Received<Option<&'a RawValue>>, ()> {
    let frame = match incoming(line)? {
        Received::Event(signal) => return Ok(Received::Event(signal)),
        Received::Response(frame) => frame,
    };
    if frame.success != Some(true)
        || !frame.command.is_some_and(|c| c.0 == command)
        || !frame.id.is_some_and(|i| i.0 == id)
    {
        return Err(());
    }
    Ok(Received::Response(frame.data))
}

/// Borrow the single delta entry; the archive validates its contents.
#[cfg(target_os = "linux")]
pub(crate) fn entries(line: &[u8]) -> Result<Received<(&RawValue, &str)>, ()> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Delta<'a> {
        #[serde(borrow)]
        entries: [&'a RawValue; 1],
        leaf_id: &'a str,
    }
    match ack(line, "get_entries", ENTRIES)? {
        Received::Response(Some(data)) => {
            let Delta {
                entries: [entry],
                leaf_id,
            } = decode_object(data.get())?;
            Ok(Received::Response((entry, leaf_id)))
        }
        Received::Response(None) => Err(()),
        Received::Event(signal) => Ok(Received::Event(signal)),
    }
}

fn decode_response(frame: &Frame<'_>, session: &str, expected: Expected<'_>) -> Result<Signal, ()> {
    let id = frame.id.as_ref().ok_or(())?.0.as_ref();
    if id.is_empty() {
        return Err(());
    }

    let command = frame.command.as_ref().ok_or(())?.0.as_ref();
    let success = frame.success.ok_or(())?;
    #[cfg(not(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe"))))]
    let Expected::Replay(request) = expected;
    #[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
    let request = match expected {
        Expected::Replay(request) => request,
        Expected::Probe(pending) => {
            if command != "get_state" || !success || id != pending {
                return Err(());
            }
            return decode_probe(frame.data, session, None);
        }
        #[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
        Expected::LocalModel(route) => {
            if command != "get_state" || !success || id != "probe" {
                return Err(());
            }
            return decode_probe(frame.data, session, Some(route));
        }
        #[cfg(target_os = "linux")]
        Expected::Cancellation => {
            return match (command, id, success) {
                ("abort_bash", "cancel", _) => Ok(Signal::AbortReply(success)),
                ("bash", "job", true) => decode_bash(frame.data),
                ("bash", "job", false) => Ok(Signal::Unresolved),
                _ => Err(()),
            };
        }
    };

    match (command, id == request, success) {
        ("get_state", false, true) => {
            let state: StateData<'_> = decode_object(frame.data.ok_or(())?.get())?;
            if state.session_id.is_empty() || state.session_id != session {
                return Err(());
            }
            Ok(Signal::Session)
        }
        ("abort_bash", false, _) => Ok(Signal::Ignore),
        ("bash", true, false) => Ok(Signal::Unresolved),
        ("bash", true, true) => decode_bash(frame.data),
        _ => Err(()),
    }
}

#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
fn decode_probe(
    data: Option<&RawValue>,
    session: &str,
    route: Option<LocalRoute<'_>>,
) -> Result<Signal, ()> {
    let state: ProbeData<'_> = decode_object(data.ok_or(())?.get())?;
    let model: ModelData<'_> = decode_object(state.model.get())?;
    let (provider, id) = route.map_or(MODEL, |r| r.model).split_once('/').ok_or(())?;
    if let Some(route) = route {
        // Inspect the effective route, not just the selector. A local alias
        // may collide with a catalog model or pick up provider defaults.
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Effective<'a> {
            api: &'a str,
            base_url: &'a str,
            supports_tools: bool,
            #[serde(borrow)]
            cost: &'a RawValue,
        }
        // Exact JSON zeros only: an f64 would read -0 or an underflowing
        // positive price such as 1e-4096 as zero.
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct Cost<'a> {
            #[serde(borrow)]
            input: &'a RawValue,
            #[serde(borrow)]
            output: &'a RawValue,
            #[serde(borrow)]
            cache_read: &'a RawValue,
            #[serde(borrow)]
            cache_write: &'a RawValue,
        }
        let active: Effective = decode_object(state.model.get())?;
        let cost: Cost = decode_object(active.cost.get())?;
        if active.api != "openai-completions"
            || active.base_url != route.base_url
            || active.supports_tools != route.draft
            || state.dump_tools.is_none()
            || [cost.input, cost.output, cost.cache_read, cost.cache_write]
                .into_iter()
                .any(|v| exact_zero(v).is_err())
        {
            return Err(());
        }
    }
    if route.is_some_and(|r| r.draft) {
        #[derive(Deserialize)]
        struct Tool<'a> {
            name: &'a str,
        }
        let [raw]: [&RawValue; 1] =
            serde_json::from_str(state.dump_tools.ok_or(())?.get()).map_err(|_| ())?;
        if decode_object::<Tool>(raw.get())?.name != "write" {
            return Err(());
        }
    } else if state
        .dump_tools
        .is_some_and(|tools| serde_json::from_str::<[(); 0]>(tools.get()).is_err())
    {
        return Err(());
    }
    if state.session_id.is_empty()
        || state.session_id != session
        || !state.is_settled
        || state.is_compacting
        || state.is_streaming
        || state.has_pending_async_work
        || state.queued_message_count != 0
        || state.message_count != route.map_or(0, |r| r.prior_messages)
        || !session_location(state.session_file, route.and_then(|r| r.history), session)
        || model.provider != provider
        || model.id != id
    {
        return Err(());
    }
    Ok(Signal::Session)
}

/// One JSON number that is exactly zero. RawValue has already validated the
/// syntax; check the significand textually so that even a positive amount
/// too small for f64 cannot round to zero. A sign, string or null is not a
/// zero-price assertion.
#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
pub(crate) fn exact_zero(raw: &RawValue) -> Result<(), cataly_protocol::ProviderHold> {
    use cataly_protocol::ProviderHold::{Payment, Unresolved};
    let value = raw.get();
    if !value.as_bytes()[0].is_ascii_digit() {
        return Err(Unresolved);
    }
    let significand = value.split(['e', 'E']).next().unwrap_or_default();
    if significand.bytes().any(|b| matches!(b, b'1'..=b'9')) {
        return Err(Payment);
    }
    Ok(())
}

#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
fn session_location(
    file: Option<Text<'_>>,
    directory: Option<&std::path::Path>,
    session: &str,
) -> bool {
    match (file, directory) {
        (None, None) => true,
        (Some(file), Some(dir)) => {
            let path = std::path::Path::new(file.0.as_ref());
            path.parent() == Some(dir)
                && path.extension().and_then(|s| s.to_str()) == Some("jsonl")
                && path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .and_then(|s| s.rsplit_once('_'))
                    .is_some_and(|(stamp, id)| !stamp.is_empty() && id == session)
        }
        _ => false,
    }
}

fn decode_bash(data: Option<&RawValue>) -> Result<Signal, ()> {
    let bash: BashData<'_> = decode_object(data.ok_or(())?.get())?;
    if !bash.output.get().starts_with('"') {
        return Err(());
    }

    if !bash.background_jobs.is_empty() {
        return Ok(Signal::Unresolved);
    }

    let outcome = match bash.exit_code {
        _ if bash.cancelled => Outcome::Cancelled,
        _ if bash.timed_out => Outcome::Failed,
        Some(0) if bash.truncated || bash.output_incomplete => Outcome::Unknown,
        Some(0) => Outcome::Succeeded,
        Some(_) => Outcome::Failed,
        None => return Ok(Signal::Unresolved),
    };
    Ok(Signal::Finished(outcome))
}

fn decode_object<'de, T: Deserialize<'de>>(json: &'de str) -> Result<T, ()> {
    // Serde also accepts positional arrays for structs. RPC requires objects.
    if !json.starts_with('{') {
        return Err(());
    }
    serde_json::from_str(json).map_err(|_| ())
}

// Missing fields use the default. Present fields must have their declared
// type: an explicit null is not an omission.
pub(crate) fn present<'de, D, T>(deserializer: D) -> Result<Option<T>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    T::deserialize(deserializer).map(Some)
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;
    use cataly_protocol::ProviderHold::{Payment, Unresolved};

    const URL: &str = "http://127.0.0.1:1/0123abcd-4567-489a-8def-0123456789ab/v1";

    fn accepted(cost: &str) -> bool {
        let frame = format!(
            concat!(
                r#"{{"type":"response","command":"get_state","success":true,"id":"probe","data":{{"#,
                r#""sessionId":"sid","isSettled":true,"isCompacting":false,"isStreaming":false,"#,
                r#""hasPendingAsyncWork":false,"queuedMessageCount":0,"messageCount":0,"dumpTools":[],"#,
                r#""model":{{"provider":"cataly-local","id":"offline","api":"openai-completions","#,
                r#""baseUrl":"{}","supportsTools":false,"cost":{}}}}}}}"#,
            ),
            URL, cost
        );
        let route = LocalRoute {
            model: MODEL,
            base_url: URL,
            history: None,
            prior_messages: 0,
            draft: false,
        };
        matches!(
            decode(frame.as_bytes(), "sid", Expected::LocalModel(route)),
            Ok(Signal::Session)
        )
    }

    fn fields(input: &str, cache_write: &str) -> String {
        format!(r#"{{"input":{input},"output":0,"cacheRead":0,"cacheWrite":{cache_write}}}"#)
    }

    #[test]
    fn effective_route_requires_four_exact_zero_prices() {
        for zero in ["0", "0.0", "0e-100", "0E+5"] {
            assert!(accepted(&fields(zero, zero)), "{zero}");
        }
        // f64 reads -0 and an underflowing positive price as zero.
        for price in [
            "-0", "1e-4096", "5e-324", "-1", "0.001", r#""0""#, "null", "[]", "{}",
        ] {
            assert!(!accepted(&fields(price, "0")), "{price}");
            assert!(!accepted(&fields("0", price)), "{price}");
        }
        for cost in [
            r#"{"input":0,"input":0,"output":0,"cacheRead":0,"cacheWrite":0}"#,
            r#"{"input":0,"output":0,"cacheRead":0}"#,
            r#"{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}"#,
            r#"[0,0,0,0]"#,
            "0",
            "null",
        ] {
            assert!(!accepted(cost), "{cost}");
        }
    }

    // Isolated OMP 19.8.4 reply to get_entries after get_state on a resumed copy.
    const OBSERVED: &str = r#"{"id":"activation","type":"response","command":"get_entries","success":true,"data":{"entries":[{"type":"custom","customType":"session_activation","id":"8067f379","parentId":"00000007","timestamp":"2026-12-19T09:38:44.476Z","runtime":{"version":"19.8.4"}}],"leafId":"8067f379"}}"#;

    #[test]
    fn entries_reply_offers_exactly_one_entry_and_leaf() {
        let Ok(Received::Response((entry, leaf))) = entries(OBSERVED.as_bytes()) else {
            panic!("missing activation");
        };
        assert_eq!(leaf, "8067f379");
        assert_eq!(
            entry.get(),
            r#"{"type":"custom","customType":"session_activation","id":"8067f379","parentId":"00000007","timestamp":"2026-12-19T09:38:44.476Z","runtime":{"version":"19.8.4"}}"#
        );
        // Harmless envelope or list metadata from another release is ignored.
        for compatible in [
            OBSERVED.replace(r#""success":true"#, r#""success":true,"elapsedMs":3"#),
            OBSERVED.replace(r#""leafId""#, r#""hasMore":false,"leafId""#),
        ] {
            assert!(
                matches!(entries(compatible.as_bytes()), Ok(Received::Response((item, id))) if item.get()==entry.get() && id == leaf),
                "{compatible}"
            );
        }
    }

    #[test]
    fn unmatched_failed_or_ambiguous_entries_replies_are_rejected_unseen() {
        let entry = r#"{"type":"custom","id":"8067f379"}"#;
        for frame in [
            // OMP's own failure envelope for a cursor it does not know.
            r#"{"id":"activation","type":"response","command":"get_entries","success":false,"error":"Unknown entries cursor: 00000007","code":"unknown_since"}"#.to_owned(),
            OBSERVED.replace(r#""id":"activation""#, r#""id":"get_entries""#),
            OBSERVED.replace(r#""id":"activation""#, r#""id":"probe""#),
            OBSERVED.replace(r#""command":"get_entries""#, r#""command":"get_tree""#),
            OBSERVED.replace(r#""type":"response""#, r#""type":"event""#),
            // Missing, empty, multiple or positional entries; missing or duplicate leaf.
            r#"{"id":"activation","type":"response","command":"get_entries","success":true}"#.to_owned(),
            r#"{"id":"activation","type":"response","command":"get_entries","success":true,"data":{"entries":[],"leafId":"00000007"}}"#.to_owned(),
            format!(r#"{{"id":"activation","type":"response","command":"get_entries","success":true,"data":{{"entries":[{entry},{entry}],"leafId":"8067f379"}}}}"#),
            format!(r#"{{"id":"activation","type":"response","command":"get_entries","success":true,"data":[[{entry}],"8067f379"]}}"#),
            format!(r#"{{"id":"activation","type":"response","command":"get_entries","success":true,"data":{{"entries":[{entry}]}}}}"#),
            format!(r#"{{"id":"activation","type":"response","command":"get_entries","success":true,"data":{{"entries":[{entry}],"leafId":"8067f379","leafId":"8067f379"}}}}"#),
            format!(r#"{{"id":"activation","type":"response","command":"get_entries","success":true,"data":{{"entries":{entry},"leafId":"8067f379"}}}}"#),
        ] {
            assert!(entries(frame.as_bytes()).is_err(), "{frame}");
        }
        // Unsolicited idle events and persistence failures keep their meaning.
        assert!(matches!(
            entries(br#"{"type":"session_settled"}"#),
            Ok(Received::Event(Signal::Ignore))
        ));
        assert!(matches!(
            entries(br#"{"type":"notice","source":"session-persistence","level":"error"}"#),
            Ok(Received::Event(Signal::StorageFailed))
        ));
    }

    #[test]
    fn exact_zero_keeps_usage_classifications() {
        let check = |json: &str| exact_zero(serde_json::from_str::<&RawValue>(json).unwrap());
        for zero in ["0", "0.0", "0e-100", "0E+5", "0.000e-4096"] {
            assert_eq!(check(zero), Ok(()), "{zero}");
        }
        for paid in ["1e-4096", "5e-324", "0.001", "1"] {
            assert_eq!(check(paid), Err(Payment), "{paid}");
        }
        for unknown in ["-0", "-1", r#""0""#, "null", "true", "[]", "{}"] {
            assert_eq!(check(unknown), Err(Unresolved), "{unknown}");
        }
    }
}
