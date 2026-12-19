use super::*;
use std::process::Stdio;
use tokio::io::AsyncReadExt;

// Stop a real pipe peer between two fragments of the confinement marker.
// The witness channel is test-only; no command may reach the peer after close.
fn close_during_marker(after: &str) -> (SessionInfo, Duration) {
    tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()
        .unwrap()
        .block_on(async {
            let control = Control {
                id: "00000000-0000-4000-8000-000000000001".into(),
                state: Mutex::default(),
                registry: Arc::new(Registry {
                    workspace: true,
                    ..Registry::default()
                }),
                wake: Notify::new(),
                done: AtomicBool::new(false),
            };
            assert!(control.lock().start());
            let mut command = tokio::process::Command::new("/bin/sh");
            command.env_clear().args(["-ec", &format!(
                "printf 'con'; printf '!' >&2; if IFS= read -r command; then exit 9; fi; {after}"
            )]);
            let mut child = supervise::piped(command)
                .stderr(Stdio::piped())
                .spawn()
                .unwrap();
            let mut witness = child.stderr.take().unwrap();
            let starts = Semaphore::new(1);
            let mut permit = Some(starts.try_acquire().unwrap());
            let exchange = drive(
                &mut child,
                &control,
                Instant::now() + PROBE_BUDGET,
                &mut permit,
                #[cfg(target_os = "linux")]
                false,
            );
            let close = async {
                let mut signal = [0];
                witness.read_exact(&mut signal).await.unwrap();
                assert_eq!(signal, [b'!']);
                assert!(control.lock().close());
                let requested = Instant::now();
                control.wake.notify_one();
                requested
            };
            let (result, requested) = tokio::join!(biased; exchange, close);
            let elapsed = requested.elapsed();
            let cleanup = if result.is_err() {
                supervise::cleanup(&mut child).await
            } else {
                Ok(())
            };
            assert!(child.id().is_none(), "launcher must be reaped");
            let end = End::from_results(result, cleanup);
            let mut state = control.lock();
            state.finish(end.cause.is_none());
            let row = control.info(&state, &end);
            assert_eq!(row.revision, 0);
            assert!(!row.cleanup_failed);
            (row, elapsed)
        })
}

#[test]
fn early_close_retains_partial_marker_and_requires_the_rest() {
    let (closed, _) = close_during_marker("printf 'fined\\n'");
    assert_eq!((closed.phase, closed.cause), (SessionPhase::Closed, None));
    for tail in ["exit 0", "printf 'fuse\\n'"] {
        let (lost, _) = close_during_marker(tail);
        assert_eq!(
            (lost.phase, lost.cause),
            (SessionPhase::Lost, Some(Fault::Isolation))
        );
    }
}

// A launcher that exits on its own races the cleanup signal; on XNU the group
// kill can see an exiting leader. Each run must still reap it and record a
// clean cleanup, never `cleanup_failed`.
#[test]
fn self_exiting_launchers_race_cleanup_without_failing_it() {
    for _ in 0..16 {
        for tail in ["exit 0", "printf 'fuse\\n'"] {
            let (lost, _) = close_during_marker(tail);
            assert_eq!(
                (lost.phase, lost.cause, lost.cleanup_failed),
                (SessionPhase::Lost, Some(Fault::Isolation), false),
                "{tail}"
            );
        }
    }
}

#[test]
fn unresponsive_launcher_uses_the_close_budget_and_is_reaped() {
    let (lost, elapsed) = close_during_marker("exec /bin/sleep 15");
    assert_eq!(
        (lost.phase, lost.cause),
        (SessionPhase::Lost, Some(Fault::Deadline))
    );
    assert!(
        elapsed >= CLOSE_BUDGET && elapsed < PROBE_BUDGET,
        "{elapsed:?}"
    );
}
