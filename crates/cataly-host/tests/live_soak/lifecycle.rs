use super::*;

fn save(live: &mut Live, question: &str) -> Offer {
    live.offer(
        Request::OfferSavedChat {
            message: question.into(),
        },
        question.into(),
        "SAVE-ONCE ",
    )
}

#[test]
#[ignore = "requires trusted local OMP and Sandlock executables"]
fn detached_save_and_resume_finish_only_the_approved_post() {
    let guard = executable("CATALY_SANDLOCK");
    let engine = executable("CATALY_OMP");
    let mut records = private_dir();
    let mut listener = local_listener();
    let mut original: Option<(String, Vec<u8>)> = None;
    for (step, (question, answer)) in [("첫 질문", "보존한 응답"), ("다음 질문", "이어 쓴 답변")]
        .into_iter()
        .enumerate()
    {
        let (mut live, spare) = connect_local(
            &guard,
            &engine,
            HostRole::LocalHistory,
            listener,
            records,
            true,
        );
        let offer = if let Some((source, _)) = &original {
            let Reply::ReviewBundle {
                revision,
                sha256,
                text,
                ..
            } = call(
                &mut live.client,
                Request::PrepareResume {
                    session: source.clone(),
                    message: question.into(),
                },
            )
            else {
                panic!("missing continuation")
            };
            let mut next = live.offer(
                Request::OfferResume { revision, sha256 },
                text,
                "RESUME-ONCE ",
            );
            next.prompt = question.into();
            next
        } else {
            save(&mut live, question)
        };
        let response = Response::new(step, answer);
        let (mut upstream, _) = partial_turn(&mut live, &offer, &response);
        let detach = Request::DetachTurns {
            sessions: vec![offer.session.clone()],
        };
        assert!(matches!(call(&mut live.client, detach), Reply::Detached));
        drop(live.client);
        // EOF on the retained spare proves the host saw the primary close and
        // skipped the ordinary reconnect grace. The POST is still incomplete.
        let mut spare = spare.unwrap();
        spare
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        assert_eq!(spare.read(&mut [0]).unwrap(), 0);
        response
            .sse
            .write_remaining_events(&mut upstream, Instant::now() + TIMEOUT);
        assert_upstream_closed(upstream);
        drop(live.host);
        no_post(&live.listener);
        records = live.records;
        listener = live.listener;
        let mut reader = HostLaunch::Files
            .spawn(Path::new(env!("CARGO_BIN_EXE_cataly-host")))
            .unwrap();
        let path = records.path().join(format!("{}.review", offer.session));
        let request = Request::RecoverReview {
            path: path.to_str().unwrap().into(),
        };
        let reply = call(&mut reader.connection, request);
        assert!(
            matches!(&reply, Reply::Preview { text, .. } if text == answer),
            "{reply:?}"
        );
        assert!(reader.shutdown().unwrap().success());
        if let Some((source, prior)) = &original {
            assert_eq!(
                &fs::read(records.path().join(format!("{source}.jsonl"))).unwrap(),
                prior
            );
        } else {
            original = Some((
                offer.session,
                fs::read(path.with_extension("jsonl")).unwrap(),
            ));
        }
    }
}

#[test]
#[ignore = "requires trusted local OMP and Sandlock executables"]
fn rejected_detach_does_not_keep_an_unfinished_response() {
    let mut live = launch(
        &executable("CATALY_SANDLOCK"),
        &executable("CATALY_OMP"),
        HostRole::LocalHistory,
    );
    let offer = save(&mut live, "retain only with consent");
    let (upstream, _) = partial_response(&mut live, &offer, "not finished");
    live.reject(Request::DetachTurns {
        sessions: vec!["not-the-turn".into()],
    });
    drop(live.client);
    assert_upstream_closed(upstream);
    drop(live.host);
    reopened_review(live.records.path(), &offer, &[RecordState::Unknown]);
    no_post(&live.listener);
}

#[test]
#[ignore = "requires trusted local OMP and Sandlock executables"]
fn silent_model_refresh_preserves_selection_until_confirmation() {
    let mut live = Live::start();
    let offer = live.chat(None, "confirm the selection");
    let response = Response::new(0, "복사할 원문");
    let (mut upstream, turn) = partial_turn(&mut live, &offer, &response);
    let Reply::TurnPin { pin, bytes, .. } = call(
        &mut live.client,
        Request::PinTurn {
            session: offer.session.clone(),
            version: turn.version,
            partial_copy: false,
        },
    ) else {
        panic!("missing stream pin")
    };
    let copy = || Request::Text {
        source: TextSource::TurnPin { pin, bytes },
        query: TextQuery::Copy { from: 0, to: bytes },
    };
    assert!(matches!(
        live.client.call(copy()).unwrap(),
        Reply::Error(Fault::Busy)
    ));
    // Stay silent past a complete expiry interval. Re-arming keeps this
    // generation alive without granting another POST or requiring new text.
    let silent_until = Instant::now() + Duration::from_secs(16);
    while Instant::now() < silent_until {
        read_session_change(&mut live.hints).unwrap();
        let snapshot = call(&mut live.client, Request::WatchTurns);
        assert_eq!(only_turn(snapshot, &offer.session), turn);
    }
    assert_turn_text(&mut live.client, &turn, response.text);
    response
        .sse
        .write_remaining_events(&mut upstream, Instant::now() + TIMEOUT);
    let done = await_turn(
        &mut live.client,
        &mut live.hints,
        &live.listener,
        &offer.session,
        |_, t| (t.phase == TurnPhase::Finished).then_some(t),
    );
    assert_eq!(done.outcome(), TurnOutcome::ResponseConfirmed);
    assert!(
        matches!(call(&mut live.client, copy()), Reply::Preview { text, .. } if text == response.text)
    );
    live.finish(1);
}

#[test]
#[ignore = "requires trusted local OMP and Sandlock executables"]
fn unresponsive_subscriber_loses_control_even_with_an_open_socket() {
    let mut live = Live::start();
    let offer = live.chat(None, "unresponsive controller");
    let (mut upstream, _) = partial_response(&mut live, &offer, "interrupted");
    // Retain both descriptors but never send another request. The relay's
    // independent 30 s upstream timeout must not be what ended the turn.
    let quiet = Instant::now();
    upstream
        .set_read_timeout(Some(Duration::from_secs(23)))
        .unwrap();
    assert_eq!(upstream.read(&mut [0]).unwrap(), 0);
    assert!(
        quiet.elapsed() >= Duration::from_secs(12),
        "lost the response grace"
    );
    drop(live.host);
    assert!(live.client.call(Request::WatchTurns).is_err());
    reopened_review(live.records.path(), &offer, &[RecordState::Unknown]);
    no_post(&live.listener);
}
