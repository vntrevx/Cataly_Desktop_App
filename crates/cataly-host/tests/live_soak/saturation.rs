//! Opt-in saturation regressions on the synthetic loopback provider:
//! CATALY_OMP=/abs/omp CATALY_SANDLOCK=/abs/sandlock cargo test --frozen --release -p cataly-host --test live_soak -- --ignored saturation::
use super::*;
use cataly_protocol::{MAX_TEXT, TurnContent};
use std::io::Write;

const FLOOD_ID: &str = "chatcmpl-flood";
// Five ASCII digits, then 1000 Hangul syllables. Every delta is valid UTF-8,
// but a byte cut at MAX_TEXT would split a syllable.
const DELTA: usize = 5 + 3 * 1000;
// Accepted before the other session runs; fits in one ReadTurn page.
const PREFIX: usize = cataly_protocol::TURN_PAGE / DELTA;
// Twice the turn limit, far below the relay's stream cap.
const FLOOD: usize = 2 * MAX_TEXT / DELTA + 1;

fn delta(index: usize) -> String {
    format!("{index:05}{}", "가나다라마".repeat(200))
}

fn event(delta: serde_json::Value) -> Vec<u8> {
    let chunk = serde_json::json!({
        "id": FLOOD_ID, "object": "chat.completion.chunk", "created": 1, "model": MODEL,
        "choices": [{"index": 0, "delta": delta, "finish_reason": null}],
    });
    format!("data: {chunk}\n\n").into_bytes()
}

fn write_chunk(stream: &mut TcpStream, deadline: Instant, bytes: &[u8]) -> std::io::Result<()> {
    stream.set_write_timeout(Some(openai_loopback::remaining(deadline)))?;
    write!(stream, "{:x}\r\n", bytes.len())?;
    stream.write_all(bytes)?;
    stream.write_all(b"\r\n")
}

fn open_flood(upstream: &mut TcpStream) {
    let deadline = Instant::now() + TIMEOUT;
    upstream
        .set_write_timeout(Some(openai_loopback::remaining(deadline)))
        .unwrap();
    upstream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n").unwrap();
    write_chunk(
        upstream,
        deadline,
        &event(serde_json::json!({"role": "assistant"})),
    )
    .unwrap();
    for index in 0..PREFIX {
        let content = serde_json::json!({"content": delta(index)});
        write_chunk(upstream, deadline, &event(content)).unwrap();
    }
}

// The provider ignores the host's stop and the relay loss: it keeps sending
// whole valid deltas, never a finish event, [DONE] or the last HTTP chunk.
// Returns how many deltas it wrote before the relay went away.
fn flood(mut upstream: TcpStream) -> thread::JoinHandle<usize> {
    thread::spawn(move || {
        let deadline = Instant::now() + TIMEOUT;
        let mut sent = PREFIX;
        while sent < FLOOD {
            let content = serde_json::json!({"content": delta(sent)});
            match write_chunk(&mut upstream, deadline, &event(content)) {
                Ok(()) => sent += 1,
                Err(e) => {
                    assert!(
                        matches!(e.kind(), ErrorKind::BrokenPipe | ErrorKind::ConnectionReset),
                        "flood write: {e}"
                    );
                    break;
                }
            }
        }
        upstream
            .set_read_timeout(Some(openai_loopback::remaining(deadline)))
            .unwrap();
        let end = upstream.read(&mut [0]);
        assert!(
            matches!(&end, Ok(0))
                || matches!(&end, Err(e) if e.kind() == ErrorKind::ConnectionReset),
            "relay connection after overflow: {end:?}"
        );
        sent
    })
}

fn find<'a>(turns: &'a [TurnInfo], session: &str) -> &'a TurnInfo {
    turns
        .iter()
        .find(|turn| turn.session == session)
        .unwrap_or_else(|| panic!("missing {session}: {turns:?}"))
}

// await_turn for several live turns. Any provider connection fails the test.
fn watch<T>(
    live: &mut Live,
    mut checkpoint: impl FnMut(&mut Connection, &[TurnInfo]) -> Option<T>,
) -> T {
    await_turns(
        &mut live.client,
        &mut live.hints,
        &live.listener,
        |client, turns| checkpoint(client, &turns),
    )
}

fn pin(client: &mut Connection, turn: &TurnInfo, partial_copy: bool) -> (u64, u64, TurnContent) {
    let request = Request::PinTurn {
        session: turn.session.clone(),
        version: turn.version,
        partial_copy,
    };
    let Reply::TurnPin {
        pin,
        session,
        version,
        bytes,
        content,
    } = call(client, request)
    else {
        panic!("missing turn pin");
    };
    assert!(session == turn.session && version == turn.version && bytes == turn.bytes);
    (pin, bytes, content)
}

fn copy(client: &mut Connection, source: TextSource, from: u64, to: u64) -> Reply {
    let query = TextQuery::Copy { from, to };
    client.call(Request::Text { source, query }).unwrap()
}

// Both receipts stay unresolved; only the flooded one records its missing tail.
fn recovered(records: &Path, receipts: [(&Offer, Option<u64>); 2]) -> Vec<RecoveryRecord> {
    let mut reader = HostLaunch::Recovery { records }
        .spawn(Path::new(env!("CARGO_BIN_EXE_cataly-host")))
        .unwrap();
    let listed = reader.connection.call(Request::Recovery);
    let described = receipts.map(|(offer, _)| {
        reader.connection.call(Request::RecordDetail {
            session: offer.session.clone(),
            kind: RecordKind::Review,
        })
    });
    assert!(reader.shutdown().unwrap().success());
    let Ok(Reply::Recovery(rows)) = listed else {
        panic!("missing recovery rows: {listed:?}");
    };
    assert_eq!(rows.len(), 2, "{rows:?}");
    for ((offer, missing), described) in receipts.into_iter().zip(described) {
        let Ok(Reply::RecordDetail(detail)) = described else {
            panic!("missing record detail: {described:?}");
        };
        assert!(
            matches!(&detail.record, RecoveryRecord { session, kind: RecordKind::Review, state: RecordState::Unknown, archived: false }
                if *session == offer.session),
            "{detail:?}"
        );
        assert!(rows.contains(&detail.record), "{rows:?}");
        assert!(
            matches!(detail.evidence, RecordEvidence::Review { bundle, missing_from, .. }
                if bundle == review_digest(offer.prompt.as_bytes()) && missing_from == missing),
            "{detail:?}"
        );
    }
    rows
}

// Every POST is held open until all responses have reached their assigned
// turns. This exercises simultaneous generation, not just idle engine slots.
#[test]
#[ignore = "requires trusted local OMP and Sandlock executables"]
fn simultaneous_streams_keep_their_own_text_and_stop_target() {
    let count: usize =
        std::env::var("CATALY_SESSION_COUNT").map_or(2, |value| value.parse().unwrap());
    assert!((1..=cataly_protocol::MAX_JOBS).contains(&count));
    let mut live = Live::start();
    assert!(matches!(
        call(&mut live.client, Request::SetCapacity { jobs: count as u32 }),
        Reply::Capacity { jobs } if jobs as usize == count
    ));
    let mut sessions = Vec::with_capacity(count);
    for index in 0..count {
        let message = format!("parallel {index}");
        let Reply::ChatOffer {
            session,
            phrase,
            sha256,
            ..
        } = call(
            &mut live.client,
            Request::OfferChat {
                previous: None,
                message: message.clone(),
            },
        )
        else {
            panic!("missing offer")
        };
        assert_eq!(sha256, review_digest(message.as_bytes()));
        let decision = Request::DecideTurn {
            session: session.clone(),
            input: phrase,
        };
        assert!(
            matches!(call(&mut live.client, decision), Reply::Turn(turn) if turn.session == session)
        );
        sessions.push((session, format!("독립 응답 {index}"), None));
    }
    let deadline = Instant::now() + cataly_protocol::APPROVAL_WINDOW;
    for _ in 0..count {
        let mut stream = pending_stream(&mut live, deadline);
        let post = read_post(&mut stream, deadline);
        let messages = post.json["messages"].as_array().unwrap();
        assert_eq!(messages.len(), 2);
        let prompt = message_text(&messages[1]).as_str().unwrap();
        let index: usize = prompt.strip_prefix("parallel ").unwrap().parse().unwrap();
        let (_, answer, slot) = &mut sessions[index];
        assert!(slot.is_none(), "duplicate POST");
        let sse = Response::new(0, answer).sse;
        sse.write_first_event(&mut stream, deadline);
        *slot = Some((stream, sse));
    }
    watch(&mut live, |client, turns| {
        assert_eq!(turns.len(), count);
        assert!(turns.iter().all(|t| t.phase != TurnPhase::Finished));
        if !turns.iter().all(|t| t.phase == TurnPhase::Responding) {
            return None;
        }
        for (id, answer, _) in &sessions {
            assert_turn_text(client, find(turns, id), answer);
        }
        Some(())
    });
    let victim = count / 2;
    let stop = Request::StopTurn {
        session: sessions[victim].0.clone(),
    };
    assert!(
        matches!(call(&mut live.client, stop), Reply::Turn(t) if t.session == sessions[victim].0)
    );
    for (i, (_, _, stream)) in sessions.iter_mut().enumerate() {
        let (mut stream, sse) = stream.take().unwrap();
        if i != victim {
            sse.write_remaining_events(&mut stream, Instant::now() + TIMEOUT);
        }
        assert_upstream_closed(stream);
    }
    watch(&mut live, |client, turns| {
        if !turns.iter().all(|t| t.phase == TurnPhase::Finished) {
            return None;
        }
        for (i, (id, answer, _)) in sessions.iter().enumerate() {
            let turn = find(turns, id);
            assert!(!turn.storage_failed);
            if i == victim {
                assert_eq!(turn.outcome(), TurnOutcome::Unknown);
            } else {
                assert_eq!(turn.outcome(), TurnOutcome::ResponseConfirmed);
                let source = TextSource::Turn {
                    session: id.clone(),
                    version: turn.version,
                };
                assert!(
                    matches!(copy(client, source, 0, turn.bytes), Reply::Preview { text, .. } if text == *answer)
                );
            }
        }
        Some(())
    });
    live.finish(count);
}

#[test]
#[ignore = "requires trusted local OMP and Sandlock executables"]
fn live_flood_past_text_limit_keeps_missing_tail_without_crossing_sessions() {
    assert_eq!(delta(0).len(), DELTA);
    // The first byte the turn could not keep: the end of the last whole delta.
    let limit = MAX_TEXT / DELTA * DELTA;
    let text: String = (0..FLOOD).map(delta).collect();
    assert!(text.is_char_boundary(limit) && !text.is_char_boundary(MAX_TEXT));
    let kept = &text[..limit];

    let mut live = Live::start();
    let flooded = live.chat(None, "synthetic flood past the turn text limit");
    live.approve_once(&flooded);
    let mut upstream = pending_post(&mut live, &flooded, &Response::new(0, ""));
    open_flood(&mut upstream);
    let prefix = &text[..PREFIX * DELTA];
    let before = await_turn(
        &mut live.client,
        &mut live.hints,
        &live.listener,
        &flooded.session,
        |client, turn| {
            assert_ne!(turn.phase, TurnPhase::Finished, "{turn:?}");
            if turn.phase != TurnPhase::Responding || turn.bytes < prefix.len() as u64 {
                return None;
            }
            assert!(
                turn.started
                    && !turn.success
                    && !turn.storage_failed
                    && turn.cause.is_none()
                    && turn.bytes == prefix.len() as u64,
                "{turn:?}"
            );
            assert_turn_text(client, &turn, prefix);
            Some(turn)
        },
    );

    // A second conversation is approved, answered and stopped on its own
    // while the first one's provider connection stays open.
    let other = live.chat(None, "synthetic independent turn beside the flood");
    assert_ne!(other.conversation, flooded.conversation);
    live.approve_once(&other);
    let partial = "다른 대화에서 멈출 응답";
    let response = Response::new(0, partial);
    let mut second = pending_post(&mut live, &other, &response);
    response
        .sse
        .write_first_event(&mut second, Instant::now() + TIMEOUT);
    watch(&mut live, |_, turns| {
        assert_eq!(turns.len(), 2);
        assert_eq!(find(turns, &flooded.session), &before);
        let turn = find(turns, &other.session);
        assert_ne!(turn.phase, TurnPhase::Finished, "{turn:?}");
        (turn.phase == TurnPhase::Responding && turn.bytes == partial.len() as u64).then_some(())
    });
    // Overlap the provider's unbounded output with the other session's stop.
    let flooding = flood(upstream);
    let stop = Request::StopTurn {
        session: other.session.clone(),
    };
    assert!(matches!(
        call(&mut live.client, stop),
        Reply::Turn(t) if t.session == other.session
            && matches!(t.phase, TurnPhase::Stopping | TurnPhase::Finished)
    ));
    let stopped = watch(&mut live, |_, turns| {
        assert_eq!(turns.len(), 2);
        assert!(find(turns, &flooded.session).bytes >= before.bytes);
        let turn = find(turns, &other.session);
        (turn.phase == TurnPhase::Finished).then(|| turn.clone())
    });
    assert_eq!(stopped.outcome(), TurnOutcome::Unknown, "{stopped:?}");
    assert!(
        stopped.cause == Some(Fault::Unavailable)
            && !stopped.storage_failed
            && stopped.bytes == partial.len() as u64,
        "{stopped:?}"
    );
    assert_turn_text(&mut live.client, &stopped, partial);
    assert_eq!(
        pin(&mut live.client, &stopped, false).2,
        TurnContent::Unconfirmed
    );
    assert_upstream_closed(second);

    // Past MAX_TEXT the host ends the turn itself and drops the relay; the
    // control connection keeps answering, and the stopped turn is untouched.
    let terminal = watch(&mut live, |client, turns| {
        assert_eq!(turns.len(), 2);
        assert_eq!(find(turns, &other.session), &stopped);
        assert!(matches!(
            call(client, Request::Resources),
            Reply::Resources {
                occupied: 2,
                revoked: false,
                ..
            }
        ));
        let turn = find(turns, &flooded.session);
        assert!(
            turn.bytes <= limit as u64 && turn.bytes.is_multiple_of(DELTA as u64) && !turn.success,
            "{turn:?}"
        );
        (turn.phase == TurnPhase::Finished).then(|| turn.clone())
    });
    let sent = flooding.join().expect("flood writer");
    assert!(
        sent > MAX_TEXT / DELTA,
        "the provider stopped early: {sent}"
    );
    assert_eq!(terminal.outcome(), TurnOutcome::Unknown, "{terminal:?}");
    assert!(
        terminal.started
            && terminal.cause == Some(Fault::TooLarge)
            && !terminal.storage_failed
            && terminal.bytes == limit as u64,
        "{terminal:?}"
    );
    // A late stop neither rewrites the result nor moves it to another turn.
    let stop = Request::StopTurn {
        session: flooded.session.clone(),
    };
    assert!(matches!(call(&mut live.client, stop), Reply::Turn(t) if t == terminal));
    let usage = Request::TurnUsage {
        session: flooded.session.clone(),
        version: terminal.version,
    };
    assert!(matches!(
        call(&mut live.client, usage),
        Reply::TurnUsage {
            attempted_body_bytes: Some(_),
            tokens: None,
            ..
        }
    ));

    // The whole unconfirmed text is never copied; an explicit partial copy
    // returns exactly the kept UTF-8 prefix and nothing past the missing tail.
    let whole = TextSource::Turn {
        session: flooded.session.clone(),
        version: terminal.version,
    };
    assert!(matches!(
        copy(&mut live.client, whole, 0, terminal.bytes),
        Reply::Error(Fault::Busy)
    ));
    let missing = TurnContent::MissingTail { from: limit as u64 };
    let (id, bytes, content) = pin(&mut live.client, &terminal, false);
    assert_eq!(content, missing);
    assert!(matches!(
        copy(
            &mut live.client,
            TextSource::TurnPin { pin: id, bytes },
            0,
            bytes
        ),
        Reply::Error(Fault::Busy)
    ));
    let (id, bytes, content) = pin(&mut live.client, &terminal, true);
    assert_eq!(content, missing);
    let source = || TextSource::TurnPin { pin: id, bytes };
    let reply = copy(&mut live.client, source(), 0, bytes);
    assert!(
        matches!(&reply, Reply::Preview { offset: 0, total, text, .. }
            if *total == limit as u64 && text.as_str() == kept),
        "wrong partial copy"
    );
    for to in [bytes - 1, bytes + 1] {
        assert!(matches!(
            copy(&mut live.client, source(), 0, to),
            Reply::Error(Fault::InvalidPath)
        ));
    }

    forget(&mut live.client, &other.session, stopped.version);
    forget(&mut live.client, &flooded.session, terminal.version);
    idle(&mut live.client, &live.host);
    let Live {
        client,
        host,
        listener,
        records,
        ..
    } = live;
    shutdown(client, host, &listener, records.path(), 2);

    // Neither receipt is confirmed, and a restart replays neither turn.
    let saved = [&flooded, &other].map(|offer| {
        let path = records.path().join(format!("{}.review", offer.session));
        let bytes = fs::read(&path).unwrap();
        (path, bytes)
    });
    let rows = recovered(
        records.path(),
        [(&flooded, Some(limit as u64)), (&other, None)],
    );
    no_post(&listener);
    let port = listener.local_addr().unwrap().port();
    let mut restarted = relaunch(
        &executable("CATALY_SANDLOCK"),
        &executable("CATALY_OMP"),
        HostRole::Local,
        listener,
        records,
    );
    assert!(matches!(
        call(&mut restarted.client, Request::ProviderStatus),
        Reply::ProviderStatus { port: p, hold: Some(ProviderHold::Unresolved), .. } if p == port
    ));
    assert!(matches!(
        call(&mut restarted.client, Request::Recovery),
        Reply::Recovery(startup) if startup == rows
    ));
    let Reply::PendingRecords { mut sessions } =
        call(&mut restarted.client, Request::PendingRecords)
    else {
        panic!("missing pending records");
    };
    sessions.sort();
    let mut expected = [flooded.session.clone(), other.session.clone()];
    expected.sort();
    assert_eq!(sessions, expected);
    for offer in [&flooded, &other] {
        assert!(matches!(
            restarted
                .client
                .call(offer.decide(offer.phrase.clone()))
                .unwrap(),
            Reply::Error(Fault::Busy)
        ));
    }
    assert_fresh_chat_blocked(&mut restarted, Fault::Busy);
    let Live {
        client,
        host,
        listener,
        records,
        ..
    } = restarted;
    shutdown(client, host, &listener, records.path(), 2);
    for (path, bytes) in saved {
        assert_eq!(fs::read(path).unwrap(), bytes);
    }
}

#[test]
#[ignore = "requires trusted local OMP and Sandlock executables"]
fn live_rebound_journal_fences_decisions_but_stops_the_running_turn() {
    let mut live = Live::start();
    let offer = live.chat(None, "synthetic turn while the journal is rebound");
    let partial = "저장소 교체 전 응답 일부";
    let (upstream, before) = partial_response(&mut live, &offer, partial);
    let tree = Descendants::of(&live.host, &offer.conversation);
    let next = live.chat(None, "synthetic decision after the journal moved");

    // Rebind only this test's private receipt directory: move it aside and
    // put an empty private directory at its path. Nothing is deleted.
    let original = live.records.path().to_owned();
    let holder = private_dir();
    let moved = holder.path().join("records");
    fs::rename(&original, &moved).unwrap();
    fs::create_dir(&original).unwrap();
    fs::set_permissions(&original, Permissions::from_mode(0o700)).unwrap();

    let decide = || next.decide(next.phrase.clone());
    for expected in [Fault::Changed, Fault::Storage] {
        let reply = live.client.call(decide()).unwrap();
        assert!(
            matches!(&reply, Reply::Error(fault) if *fault == expected),
            "{reply:?}"
        );
        no_post(&live.listener);
    }
    let fresh = live.chat(None, "synthetic fresh decision on a failed journal");
    assert!(matches!(
        live.client
            .call(fresh.decide(fresh.phrase.clone()))
            .unwrap(),
        Reply::Error(Fault::Storage)
    ));
    no_post(&live.listener);
    assert_eq!(
        only_turn(call(&mut live.client, Request::WatchTurns), &offer.session),
        before
    );

    // The running turn still stops. Its receipt cannot be finished, so the
    // turn reports a storage failure instead of any confirmation.
    let stop = Request::StopTurn {
        session: offer.session.clone(),
    };
    assert!(matches!(
        call(&mut live.client, stop),
        Reply::Turn(t) if t.session == offer.session
            && matches!(t.phase, TurnPhase::Stopping | TurnPhase::Finished)
    ));
    let terminal = await_turn(
        &mut live.client,
        &mut live.hints,
        &live.listener,
        &offer.session,
        |_, turn| (turn.phase == TurnPhase::Finished).then_some(turn),
    );
    assert_eq!(terminal.outcome(), TurnOutcome::Unknown, "{terminal:?}");
    assert!(
        terminal.cause == Some(Fault::Unavailable)
            && terminal.storage_failed
            && terminal.bytes == partial.len() as u64,
        "{terminal:?}"
    );
    assert_turn_text(&mut live.client, &terminal, partial);
    assert_upstream_closed(upstream);
    tree.settle();
    let forget = Request::ForgetTurn {
        session: offer.session.clone(),
        version: terminal.version,
    };
    assert!(matches!(
        live.client.call(forget).unwrap(),
        Reply::Error(Fault::Cleanup)
    ));

    // Restoring the original directory does not re-enable decisions.
    assert!(fs::read_dir(&original).unwrap().next().is_none());
    fs::remove_dir(&original).unwrap();
    fs::rename(&moved, &original).unwrap();
    let later = live.chat(None, "synthetic decision after restoring the journal");
    assert!(matches!(
        live.client
            .call(later.decide(later.phrase.clone()))
            .unwrap(),
        Reply::Error(Fault::Storage)
    ));
    no_post(&live.listener);

    let Live {
        client,
        host,
        listener,
        records,
        ..
    } = live;
    shutdown(client, host, &listener, records.path(), 1);
    assert_unresolved_restart(listener, records, &offer, &[RecordState::Pending], None);
}
