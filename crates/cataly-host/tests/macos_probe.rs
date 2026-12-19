//! Native, opt-in Engine and session diagnostics. The same source compiles without
//! libtest as a standalone OMP RPC peer; no shell or extra Cargo target.
#![cfg(all(target_os = "macos", any(not(test), feature = "macos-probe")))]

const CANARY: &str = "cataly-diagnostic-test-project-canary";
// OMP's bundled addon for this architecture, the other one, and inert content.
const NATIVES: &str = if cfg!(target_arch = "aarch64") {
    "pi_natives.darwin-arm64.node"
} else {
    "pi_natives.darwin-x64.node"
};
const OTHER: &str = if cfg!(target_arch = "aarch64") {
    "pi_natives.darwin-x64.node"
} else {
    "pi_natives.darwin-arm64.node"
};
const ADDON: &[u8] = b"cataly inert natives fixture\n";

#[cfg(test)]
#[path = "support/host_path.rs"]
mod host_path;
#[cfg(test)]
#[path = "support/macos_wait.rs"]
mod macos_wait;

#[cfg(test)]
mod tests {
    use super::{
        CANARY,
        host_path::test_host,
        macos_wait::{disconnect, wait_for_exit},
    };
    use cataly_protocol::{
        Connection, Deadline, Fault, HostLaunch, HostRole, Reply, Request, SessionInfo,
        SessionPhase, SpawnedHost, read_session_change,
    };
    use std::borrow::Cow;
    use std::fs::{self, Permissions};
    use std::io::{ErrorKind, Read};
    use std::os::fd::OwnedFd;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::os::unix::net::UnixStream;
    use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
    use std::path::{Path, PathBuf};
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    fn host() -> PathBuf {
        match test_host() {
            Cow::Borrowed(cargo_host) => cargo_host.canonicalize().unwrap(),
            Cow::Owned(installed) => installed,
        }
    }

    fn exchange(engine: &Path, request: Request) -> Reply {
        let mut launched = HostLaunch::Engine {
            engine,
            receipt: None,
        }
        .spawn(&host())
        .unwrap();
        let reply = launched.connection.call(request);
        let status = launched.shutdown().unwrap();
        let reply = reply.unwrap();
        assert!(
            status.success(),
            "Engine host exited with {status}: {reply:?}"
        );
        reply
    }

    fn rejects_launch(launch: HostLaunch<'_>, host: &Path, expected: ErrorKind) {
        match launch.spawn(host) {
            Ok(launched) => panic!("unexpected launch: {:?}", launched.shutdown()),
            Err(error) => assert_eq!(error.kind(), expected, "{error}"),
        }
    }

    // Darwin files inherit their directory's group, under /private/tmp
    // wheel, and only a member may set setgid. Take the caller's group.
    fn own_group(path: &Path) {
        use std::os::unix::fs::MetadataExt;
        let gid = rustix::process::getegid().as_raw();
        if fs::symlink_metadata(path).unwrap().gid() != gid {
            std::os::unix::fs::chown(path, None, Some(gid)).unwrap();
        }
    }

    // A silently dropped special bit would turn a rejection into a pass.
    fn set_mode(path: &Path, mode: u32) {
        use std::os::unix::fs::MetadataExt;
        fs::set_permissions(path, Permissions::from_mode(mode)).unwrap();
        assert_eq!(
            fs::symlink_metadata(path).unwrap().mode() & 0o7777,
            mode,
            "{}",
            path.display()
        );
    }

    fn probe_cli(engine: &Path) -> std::process::Output {
        diagnostic_cli("probe", engine)
    }

    fn diagnostic_cli(command: &str, engine: &Path) -> std::process::Output {
        Command::new(host())
            .arg(command)
            .arg(engine)
            .env_clear()
            .current_dir("/")
            .stdin(Stdio::null())
            .output()
            .unwrap()
    }

    fn host_with_extra_fd() -> Command {
        let mut command = Command::new("/bin/sh");
        command
            .args(["-c", "exec \"$@\" 9</dev/null", "cataly-probe-fixture"])
            .arg(host())
            .env_clear()
            .current_dir("/");
        command
    }

    fn assert_probe_failure(run: std::process::Output, diagnostic: &str) {
        assert_eq!(run.status.code(), Some(2));
        assert!(run.stdout.is_empty());
        assert_eq!(run.stderr, diagnostic.as_bytes());
    }

    #[test]
    fn macos_probe_cli_reports_prepare_and_confinement() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let missing = dir.path().join(CANARY);
        assert_probe_failure(probe_cli(&missing), "probe: Missing stage=prepare\n");
        assert_probe_failure(
            diagnostic_cli("probe-setup", &missing),
            "probe-setup: Missing stage=prepare\n",
        );

        // A non-stdio descriptor survives exec; the trampoline must refuse
        // it before writing the marker or starting the candidate engine.
        let run = host_with_extra_fd()
            .args(["probe", "/usr/bin/true"])
            .stdin(Stdio::null())
            .output()
            .unwrap();
        assert_probe_failure(run, "probe: Isolation stage=confinement\n");
    }

    #[test]
    fn macos_engine_check_reports_missing() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let missing = dir.path().join("not-installed");
        for (label, request) in [
            ("Check", Request::Check),
            ("CheckSetup", Request::CheckSetup),
        ] {
            let reply = exchange(&missing, request);
            assert!(
                matches!(reply, Reply::Error(Fault::Missing)),
                "{label}: {reply:?}"
            );
        }
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
    }

    #[test]
    fn macos_engine_rejects_relative_and_untrusted_paths() {
        // The launcher and CLI reject relative arguments before wire exchange.
        let relative = Path::new("usr/bin/true");
        rejects_launch(
            HostLaunch::Engine {
                engine: relative,
                receipt: None,
            },
            &host(),
            ErrorKind::InvalidInput,
        );
        assert_eq!(probe_cli(relative).status.code(), Some(2));

        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let parent = dir.path().join("parent");
        let bin = parent.join("bin");
        fs::create_dir_all(&bin).unwrap();
        for path in [&parent, &bin] {
            fs::set_permissions(path, Permissions::from_mode(0o700)).unwrap();
        }
        let engine = bin.join("engine");
        fs::copy("/usr/bin/true", &engine).unwrap();
        fs::set_permissions(&engine, Permissions::from_mode(0o700)).unwrap();
        let leaf_link = bin.join("link");
        let parent_link = dir.path().join("alias");
        symlink(&engine, &leaf_link).unwrap();
        symlink(&parent, &parent_link).unwrap();
        let assert_denied = |path: &Path| {
            for (label, request) in [
                ("Check", Request::Check),
                ("CheckSetup", Request::CheckSetup),
            ] {
                let reply = exchange(path, request);
                assert!(
                    matches!(reply, Reply::Error(Fault::Isolation | Fault::Denied)),
                    "{label} {}: {reply:?}",
                    path.display()
                );
            }
        };
        assert_denied(&leaf_link);
        assert_denied(&parent_link.join("bin/engine"));
        let folded = bin.join("ENGINE");
        if folded.try_exists().unwrap() {
            assert_denied(&folded);
        }

        own_group(&engine);
        for mode in [0o600, 0o702, 0o720, 0o2700, 0o4700] {
            set_mode(&engine, mode);
            assert_denied(&engine);
        }
        fs::set_permissions(&engine, Permissions::from_mode(0o700)).unwrap();
        for path in [&parent, &bin] {
            fs::set_permissions(path, Permissions::from_mode(0o770)).unwrap();
            assert_denied(&engine);
            fs::set_permissions(path, Permissions::from_mode(0o700)).unwrap();
        }
    }

    #[test]
    fn macos_engine_denies_actions_without_writes() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let input = dir.path().join("synthetic.txt");
        fs::write(&input, b"keep me").unwrap();
        let missing = dir.path().join("not-installed");
        for request in [
            Request::PrepareCancel,
            Request::OpenSession,
            Request::Open {
                path: dir.path().to_str().unwrap().into(),
            },
        ] {
            let reply = exchange(&missing, request);
            assert!(matches!(reply, Reply::Error(Fault::Denied)), "{reply:?}");
        }
        assert_eq!(fs::read(&input).unwrap(), b"keep me");
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[test]
    fn macos_engine_rejects_receipt_before_resolving_host() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let receipt = dir.path().join("offline.check");
        let absent_host = dir.path().join("not-installed");
        let installed_host = host();
        for path in [
            Path::new("relative-host"),
            absent_host.as_path(),
            installed_host.as_path(),
        ] {
            rejects_launch(
                HostLaunch::Engine {
                    engine: Path::new("/usr/bin/true"),
                    receipt: Some(&receipt),
                },
                path,
                ErrorKind::Unsupported,
            );
        }
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
    }

    fn compile_peer(dir: &Path, name: &str) -> PathBuf {
        let engine = dir.join(name);
        let compiler = std::env::var_os("RUSTC").unwrap_or_else(|| "rustc".into());
        let mut build = Command::new(compiler);
        build
            .args(["--edition=2024", "--crate-name", "cataly_macos_probe_peer"])
            .arg(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/macos_probe.rs"))
            .arg("-o")
            .arg(&engine);
        // The peer expects exactly the grant of the host build under test.
        if cfg!(feature = "macos-bundled-omp") {
            build.args(["--cfg", "feature=\"macos-bundled-omp\""]);
        }
        let build = build.output().unwrap();
        assert!(
            build.status.success(),
            "standalone peer compilation failed: {}",
            String::from_utf8_lossy(&build.stderr)
        );
        fs::set_permissions(&engine, Permissions::from_mode(0o700)).unwrap();
        engine
    }

    fn create_project(dir: &Path) -> PathBuf {
        let project = dir.join("project");
        fs::create_dir(&project).unwrap();
        fs::write(project.join("canary.txt"), CANARY).unwrap();
        project
    }

    fn assert_project_unchanged(project: &Path) {
        assert_eq!(
            fs::read(project.join("canary.txt")).unwrap(),
            CANARY.as_bytes()
        );
        assert_eq!(fs::read_dir(project).unwrap().count(), 1);
    }

    #[test]
    fn macos_engine_check_and_cli_use_confined_peer() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let engine = compile_peer(dir.path(), "check-peer");
        let project = create_project(dir.path());

        let reply = exchange(&engine, Request::Check);
        assert!(matches!(reply, Reply::Checked), "{reply:?}");
        let run = probe_cli(&engine);
        assert!(
            run.status.success(),
            "{}",
            String::from_utf8_lossy(&run.stderr)
        );
        assert_eq!(
            run.stdout,
            b"rpc-ui=verified session=ephemeral idle=true shutdown=confirmed\n"
        );
        assert!(run.stderr.is_empty());
        assert_project_unchanged(&project);
    }

    #[test]
    fn macos_probe_cli_reports_rpc_and_shutdown_stages_without_engine_output() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let project = create_project(dir.path());
        let mut engine = compile_peer(dir.path(), "probe-peer");
        for (name, diagnostic) in [
            ("fail-ready", "probe: Storage stage=ready\n"),
            ("fail-state", "probe: Protocol stage=state\n"),
            ("fail-drain", "probe: Protocol stage=shutdown\n"),
            ("fail-exit", "probe: Exited stage=shutdown\n"),
        ] {
            let path = engine.with_file_name(name);
            fs::rename(&engine, &path).unwrap();
            engine = path;
            assert_probe_failure(probe_cli(&engine), diagnostic);
            if name == "fail-state" {
                let reply = exchange(&engine, Request::Check);
                assert!(matches!(reply, Reply::Error(Fault::Protocol)), "{reply:?}");
            }
            assert_project_unchanged(&project);
        }
    }

    #[test]
    fn macos_engine_check_setup_and_cli_use_confined_peer() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let engine = compile_peer(dir.path(), "setup-peer");
        let project = create_project(dir.path());

        let reply = exchange(&engine, Request::CheckSetup);
        assert!(matches!(reply, Reply::Checked), "{reply:?}");
        let run = diagnostic_cli("probe-setup", &engine);
        assert!(run.status.success(), "setup CLI failed: {}", run.status);
        assert!(run.stderr.is_empty(), "unexpected setup stderr");
        assert!(
            run.stdout
                == b"rpc-ui=verified setup=acknowledged prompt=not-sent shutdown=confirmed\n",
            "unexpected setup stdout"
        );
        assert_project_unchanged(&project);
    }

    #[test]
    fn macos_engine_check_setup_requires_ack_and_clean_shutdown_without_leaking_profile() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let project = create_project(dir.path());
        let mut engine = compile_peer(dir.path(), "setup-peer");
        for (name, fault, diagnostic) in [
            (
                "fail-setup-ack",
                Fault::Protocol,
                "probe-setup: Protocol stage=setup\n",
            ),
            (
                "fail-setup-persistence",
                Fault::Storage,
                "probe-setup: Storage stage=shutdown\n",
            ),
        ] {
            let path = engine.with_file_name(name);
            fs::rename(&engine, &path).unwrap();
            engine = path;

            let reply = exchange(&engine, Request::CheckSetup);
            assert!(
                matches!(reply, Reply::Error(error) if error == fault),
                "{reply:?}"
            );
            let run = diagnostic_cli("probe-setup", &engine);
            assert_eq!(run.status.code(), Some(2), "{name}");
            assert!(run.stdout.is_empty(), "{name}: unexpected setup stdout");
            assert!(
                run.stderr == diagnostic.as_bytes(),
                "{name}: missing or unsanitized setup diagnostic"
            );
            assert_project_unchanged(&project);
        }
    }

    fn session(reply: Reply) -> SessionInfo {
        let Reply::Session(row) = reply else {
            panic!("expected session, got {reply:?}");
        };
        row
    }

    fn snapshot(reply: Reply) -> Vec<SessionInfo> {
        let Reply::Sessions(rows) = reply else {
            panic!("expected session snapshot, got {reply:?}");
        };
        rows
    }

    struct SessionHints<'a> {
        socket: &'a UnixStream,
        deadline: Instant,
    }

    impl SessionHints<'_> {
        fn assert_empty(&self) {
            let mut socket = self.socket;
            socket.set_nonblocking(true).unwrap();
            let result = socket.read(&mut [0]);
            socket.set_nonblocking(false).unwrap();
            assert_eq!(result.unwrap_err().kind(), ErrorKind::WouldBlock);
        }

        fn consume(&self) {
            read_session_change(&mut Deadline::new(self.socket, self.deadline))
                .expect("expected a session change before the session deadline");
            // Concurrent changes must coalesce until the next arm.
            self.assert_empty();
        }
    }

    fn await_sessions(
        call: &mut dyn FnMut(Request) -> Reply,
        hints: &SessionHints<'_>,
        ids: &[String],
        phase: SessionPhase,
        revision: u64,
    ) -> Vec<SessionInfo> {
        loop {
            // Every preceding watch, including one that returned the target
            // snapshot, leaves one arm. Consume it before watching again.
            hints.consume();
            let rows = snapshot(call(Request::WatchSessions));
            assert!(
                rows.len() == ids.len()
                    && ids.iter().all(|id| rows.iter().any(|row| &row.id == id))
                    && rows.iter().all(|row| {
                        row.cause.is_none()
                            && !row.cleanup_failed
                            && row.phase != SessionPhase::Lost
                            && (row.phase != SessionPhase::Closed || phase == SessionPhase::Closed)
                            && row.revision <= revision
                    }),
                "unexpected snapshot while waiting for {phase:?}/{revision}: {rows:?}"
            );
            if rows
                .iter()
                .all(|row| (row.phase, row.revision) == (phase, revision))
            {
                return rows;
            }
        }
    }

    fn await_session(
        call: &mut dyn FnMut(Request) -> Reply,
        hints: &SessionHints<'_>,
        accepted: &SessionInfo,
        expected: (SessionPhase, u64, Option<Fault>),
    ) -> SessionInfo {
        loop {
            hints.consume();
            let [row]: [SessionInfo; 1] = snapshot(call(Request::WatchSessions))
                .try_into()
                .expect("expected one session");
            assert_eq!(row.id, accepted.id);
            assert!(!row.cleanup_failed, "{row:?}");
            if (row.phase, row.revision, row.cause) == expected {
                return row;
            }
            // Completion may coalesce with acceptance or follow its hint.
            // Only wait again if this watch still shows the accepted state.
            assert_eq!(&row, accepted);
        }
    }

    fn assert_project_listing(role: HostRole, path: &str, reply: Reply) {
        if role == HostRole::Workspace {
            assert!(
                matches!(
                    &reply,
                    Reply::Listing { root, dir, entries, partial: false }
                        if root == path && dir.is_empty()
                            && matches!(entries.as_slice(), [entry] if entry.name == "canary.txt" && !entry.directory)
                ),
                "{role:?} project listing: {reply:?}"
            );
        } else {
            assert!(matches!(reply, Reply::Error(Fault::Denied)), "{reply:?}");
        }
    }

    fn check_fixture_requests(
        call: &mut dyn FnMut(Request) -> Reply,
        role: HostRole,
        path: &str,
        session: &str,
    ) {
        assert_project_listing(role, path, call(Request::List { dir: String::new() }));
        let preview = call(Request::Preview {
            path: "canary.txt".into(),
        });
        if role == HostRole::Workspace {
            assert!(
                matches!(&preview, Reply::Preview { text, .. } if text == CANARY),
                "{preview:?}"
            );
        } else {
            assert!(
                matches!(preview, Reply::Error(Fault::Denied)),
                "{preview:?}"
            );
        }

        // The fixture rejects all frames other than its two matched get_state calls.
        for (action, request) in [
            (
                "offer prompt",
                Request::OfferChat {
                    previous: None,
                    message: "synthetic input, not for the engine".into(),
                },
            ),
            (
                "prepare project edit",
                Request::PrepareEdit {
                    paths: vec!["canary.txt".into()],
                    instruction: "synthetic edit, not for the engine".into(),
                },
            ),
            ("prepare approval", Request::PrepareCancel),
            (
                "decide approval",
                Request::DecideTurn {
                    session: session.into(),
                    input: "synthetic approval, not for the engine".into(),
                },
            ),
        ] {
            let reply = call(request);
            assert!(
                matches!(reply, Reply::Error(Fault::Denied)),
                "{role:?} {action}: {reply:?}"
            );
        }
    }

    fn with_session_host(
        launch: HostLaunch<'_>,
        role: HostRole,
        check: impl FnOnce(&mut dyn FnMut(Request) -> Reply, SessionHints<'_>),
    ) {
        with_launched_session_host(launch.spawn(&host()).unwrap(), role, check);
    }

    fn with_launched_session_host(
        mut launched: SpawnedHost,
        role: HostRole,
        check: impl FnOnce(&mut dyn FnMut(Request) -> Reply, SessionHints<'_>),
    ) {
        let result = catch_unwind(AssertUnwindSafe(|| {
            let limit = Instant::now() + Duration::from_secs(25);
            let hints = SessionHints {
                socket: launched.hints.as_ref().expect("session hint socket"),
                deadline: limit,
            };
            assert!(launched.standby.is_none());
            let caps = launched.connection.negotiate().unwrap();
            assert_eq!(caps.role, role);
            assert!(caps.hints && !caps.standby, "{caps:?}");
            let mut call = |request| {
                assert!(Instant::now() < limit, "{role:?} session deadline");
                let reply = launched.connection.call(request).unwrap();
                assert!(Instant::now() < limit, "{role:?} deadline: {reply:?}");
                reply
            };
            check(&mut call, hints);
        }));

        // Also close the connection on an assertion failure so the host can
        // finish cleanup. A stuck host must not hang the native gate.
        let mut child = disconnect(launched);
        let exit = wait_for_exit(&mut child, Instant::now() + Duration::from_secs(10));
        if !matches!(exit, Ok(Some(_))) {
            let _ = child.kill();
            let _ = child.wait();
        }
        if let Err(panic) = result {
            resume_unwind(panic);
        }
        let status = exit
            .expect("could not wait for session host")
            .expect("session host did not exit after control EOF");
        assert!(status.success(), "{role:?} host exited with {status}");
    }

    fn exercise_sessions(
        launch: HostLaunch<'_>,
        role: HostRole,
        fixture_project: Option<&Path>,
        jobs: u32,
        rounds: usize,
    ) {
        use SessionPhase::{Checking, Closed, Closing, Opening, Ready};

        let path = fixture_project.map(|p| p.to_str().unwrap());
        with_session_host(launch, role, |call, hints| {
            assert!(snapshot(call(Request::Sessions)).is_empty());
            let capacity = call(Request::SetCapacity { jobs });
            assert!(
                matches!(capacity, Reply::Capacity { jobs: n } if n == jobs),
                "{capacity:?}"
            );
            if let Some(path) = path {
                // Select content before startup: the Workspace host may read
                // it, but neither diagnostic worker may inherit the project.
                assert_project_listing(role, path, call(Request::Open { path: path.into() }));
            }

            let mut generations = Vec::with_capacity(jobs as usize * rounds);
            for _ in 0..rounds {
                // Arm before opening; a worker may become ready at any time.
                // The empty watch itself is not a change.
                assert!(snapshot(call(Request::WatchSessions)).is_empty());
                hints.assert_empty();
                let first = generations.len();
                for _ in 0..jobs {
                    let row = session(call(Request::OpenSession));
                    assert_eq!((row.phase, row.revision), (Opening, 0), "{row:?}");
                    assert!(!generations.contains(&row.id), "reused session ID: {row:?}");
                    generations.push(row.id);
                }
                // All opens are submitted before waiting. The peers stay
                // alive until close, so all workers overlap even if they start in order.
                let ids = &generations[first..];
                await_sessions(call, &hints, ids, Ready, 1);

                if let Some(path) = path {
                    check_fixture_requests(call, role, path, &ids[0]);
                }

                for id in ids {
                    let row = session(call(Request::RefreshSession { id: id.clone() }));
                    assert_eq!(&row.id, id);
                    assert_eq!((row.phase, row.revision), (Checking, 1), "{row:?}");
                }
                await_sessions(call, &hints, ids, Ready, 2);

                for id in ids {
                    let row = session(call(Request::CloseSession { id: id.clone() }));
                    assert_eq!(&row.id, id);
                    assert!(matches!(row.phase, Closing | Closed), "{row:?}");
                    assert_eq!(row.revision, 2, "{row:?}");
                }
                let terminal = await_sessions(call, &hints, ids, Closed, 2);
                for row in terminal {
                    let id = row.id.clone();
                    let reply = call(Request::AcknowledgeSession(row));
                    assert!(
                        matches!(&reply, Reply::Acknowledged { id: ack } if *ack == id),
                        "{reply:?}"
                    );
                }
                // Acknowledgements share the last arm. Finish unarmed.
                hints.consume();
                assert!(snapshot(call(Request::Sessions)).is_empty());
            }
        });
    }

    fn session_launches(engine: &Path) -> [(HostLaunch<'_>, HostRole); 2] {
        [
            (HostLaunch::Sessions { engine }, HostRole::Sessions),
            (HostLaunch::Workspace { engine }, HostRole::Workspace),
        ]
    }

    #[test]
    fn macos_session_roles_reject_missing_engine_and_excess_capacity() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let engine = dir.path().join("not-installed");
        for (launch, role) in session_launches(&engine) {
            with_session_host(launch, role, |call, _| {
                let reply = call(Request::SetCapacity { jobs: 5 });
                assert!(
                    matches!(reply, Reply::Error(Fault::Capacity)),
                    "{role:?} allowed excess capacity: {reply:?}"
                );
                let reply = call(Request::OpenSession);
                assert!(
                    matches!(reply, Reply::Error(Fault::Missing)),
                    "{role:?} missing engine: {reply:?}"
                );
                assert!(snapshot(call(Request::Sessions)).is_empty());
            });
        }
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
    }

    #[test]
    fn macos_sessions_and_workspace_use_confined_peers() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let engine = compile_peer(dir.path(), "session-peer");
        let project = create_project(dir.path());
        for (launch, role) in session_launches(&engine) {
            exercise_sessions(launch, role, Some(&project), 4, 2);
            assert_project_unchanged(&project);
        }
    }

    #[test]
    fn macos_host_exits_cleanly_on_control_eof_with_ready_sessions() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        // This peer expects only the initial get_state and then engine stdin EOF.
        let engine = compile_peer(dir.path(), "check-peer");
        let project = create_project(dir.path());
        for (launch, role) in session_launches(&engine) {
            with_session_host(launch, role, |call, hints| {
                assert!(snapshot(call(Request::WatchSessions)).is_empty());
                let ids: [String; 2] = std::array::from_fn(|_| {
                    let opened = session(call(Request::OpenSession));
                    assert_eq!(
                        (opened.phase, opened.revision),
                        (SessionPhase::Opening, 0),
                        "{opened:?}"
                    );
                    opened.id
                });
                assert_ne!(ids[0], ids[1]);
                await_sessions(call, &hints, &ids, SessionPhase::Ready, 1);
                // Leave both workers live; with_session_host closes the
                // controller sockets and requires a bounded clean host exit.
            });
            assert_project_unchanged(&project);
        }
    }

    #[test]
    fn macos_workspace_rejects_inherited_fd_without_losing_project_or_control() {
        use SessionPhase::{Lost, Opening};

        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let engine = compile_peer(dir.path(), "session-peer");
        let project = create_project(dir.path());
        let path = project.to_str().unwrap();
        let role = HostRole::Workspace;
        let (control, input) = UnixStream::pair().unwrap();
        let (hints, output) = UnixStream::pair().unwrap();
        let child = host_with_extra_fd()
            .args(["connect", role.argument()])
            .arg(engine)
            .stdin(Stdio::from(OwnedFd::from(input)))
            .stdout(Stdio::from(OwnedFd::from(output)))
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let launched = SpawnedHost {
            child,
            connection: Connection::new(control, role, Duration::from_secs(5)),
            hints: Some(hints),
            standby: None,
        };

        with_launched_session_host(launched, role, |call, hints| {
            assert_project_listing(role, path, call(Request::Open { path: path.into() }));
            assert!(snapshot(call(Request::WatchSessions)).is_empty());
            hints.assert_empty();
            let opened = session(call(Request::OpenSession));
            assert_eq!((opened.phase, opened.revision), (Opening, 0), "{opened:?}");
            let lost = await_session(call, &hints, &opened, (Lost, 0, Some(Fault::Isolation)));

            check_fixture_requests(call, role, path, &lost.id);
            let rows = snapshot(call(Request::Sessions));
            assert_eq!(rows.as_slice(), std::slice::from_ref(&lost));
            let reply = call(Request::AcknowledgeSession(lost));
            assert!(
                matches!(&reply, Reply::Acknowledged { id } if id == &opened.id),
                "{reply:?}"
            );
            hints.consume();
            assert!(snapshot(call(Request::Sessions)).is_empty());
        });
        assert_project_unchanged(&project);
    }

    #[test]
    fn macos_workspace_refresh_exit_preserves_cause_and_allows_another_session() {
        use SessionPhase::{Checking, Closed, Closing, Lost, Opening, Ready};

        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let engine = compile_peer(dir.path(), "refresh-exit-peer");
        let project = create_project(dir.path());
        let launch = HostLaunch::Workspace { engine: &engine };
        with_session_host(launch, HostRole::Workspace, |call, hints| {
            let mut previous = None;
            for exits in [true, false] {
                assert!(snapshot(call(Request::WatchSessions)).is_empty());
                let opened = session(call(Request::OpenSession));
                assert_eq!((opened.phase, opened.revision), (Opening, 0), "{opened:?}");
                assert_ne!(previous.as_ref(), Some(&opened.id));
                await_session(call, &hints, &opened, (Ready, 1, None));
                let id = opened.id;
                let checking = session(call(Request::RefreshSession { id: id.clone() }));
                assert_eq!(checking.id, id);
                assert_eq!(
                    (checking.phase, checking.revision),
                    (Checking, 1),
                    "{checking:?}"
                );
                await_session(call, &hints, &checking, (Ready, 2, None));

                let terminal = if exits {
                    let checking = session(call(Request::RefreshSession { id: id.clone() }));
                    assert_eq!(checking.id, id);
                    assert_eq!(
                        (checking.phase, checking.revision),
                        (Checking, 2),
                        "{checking:?}"
                    );
                    await_session(call, &hints, &checking, (Lost, 2, Some(Fault::Exited)))
                } else {
                    let closing = session(call(Request::CloseSession { id: id.clone() }));
                    assert_eq!(closing.id, id);
                    assert!(matches!(closing.phase, Closing | Closed), "{closing:?}");
                    assert_eq!(closing.revision, 2, "{closing:?}");
                    await_session(call, &hints, &closing, (Closed, 2, None))
                };
                let reply = call(Request::AcknowledgeSession(terminal));
                assert!(
                    matches!(&reply, Reply::Acknowledged { id: ack } if *ack == id),
                    "{reply:?}"
                );
                hints.consume();
                assert!(snapshot(call(Request::Sessions)).is_empty());
                previous = Some(id);
            }
        });
        assert_project_unchanged(&project);
    }

    fn install_natives(dir: &Path) -> PathBuf {
        for name in [super::NATIVES, super::OTHER] {
            let path = dir.join(name);
            fs::write(&path, super::ADDON).unwrap();
            fs::set_permissions(&path, Permissions::from_mode(0o644)).unwrap();
        }
        dir.join(super::NATIVES)
    }

    // The peer asserts its own access: an opt-in build grants the exact
    // addon read-only, a standard build ignores it, never the other sibling.
    #[test]
    fn macos_natives_sidecar_follows_build_opt_in() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        let check = compile_peer(dir.path(), "check-peer");
        let peer = compile_peer(dir.path(), "session-peer");
        let natives = install_natives(dir.path());
        let project = create_project(dir.path());

        let reply = exchange(&check, Request::Check);
        assert!(matches!(reply, Reply::Checked), "{reply:?}");
        for (launch, role) in session_launches(&peer) {
            exercise_sessions(launch, role, Some(&project), 2, 1);
            assert_project_unchanged(&project);
        }
        assert_eq!(fs::read(&natives).unwrap(), super::ADDON);
    }

    #[cfg(feature = "macos-bundled-omp")]
    #[test]
    fn macos_bundled_natives_reject_unsafe_installs() {
        let dir = tempfile::tempdir_in("/private/tmp").unwrap();
        // Never started: every case must stop at the installation check.
        let engine = dir.path().join("omp");
        fs::copy("/usr/bin/true", &engine).unwrap();
        fs::set_permissions(&engine, Permissions::from_mode(0o700)).unwrap();
        let natives = install_natives(dir.path());
        let assert_isolated = |what: &str| {
            let reply = exchange(&engine, Request::Check);
            assert!(
                matches!(reply, Reply::Error(Fault::Isolation)),
                "{what}: {reply:?}"
            );
            for (launch, role) in session_launches(&engine) {
                with_session_host(launch, role, |call, _| {
                    let reply = call(Request::OpenSession);
                    assert!(
                        matches!(reply, Reply::Error(Fault::Isolation)),
                        "{what} {role:?}: {reply:?}"
                    );
                    assert!(snapshot(call(Request::Sessions)).is_empty());
                });
            }
        };

        own_group(&natives);
        for mode in [0o664, 0o646, 0o2644, 0o4644] {
            set_mode(&natives, mode);
            assert_isolated(&format!("mode {mode:o}"));
        }
        fs::set_permissions(&natives, Permissions::from_mode(0o644)).unwrap();
        let linked = dir.path().join("linked");
        fs::hard_link(&natives, &linked).unwrap();
        assert_isolated("second name");
        fs::remove_file(&linked).unwrap();

        let addon = dir.path().join("addon");
        let folded = dir.path().join(super::NATIVES.to_uppercase());
        fs::rename(&natives, &folded).unwrap();
        if natives.try_exists().unwrap() {
            assert_isolated("case-folded alias");
        }
        fs::rename(&folded, &addon).unwrap();
        for target in [addon.clone(), dir.path().join("absent")] {
            symlink(&target, &natives).unwrap();
            assert_isolated(&format!("link to {}", target.display()));
            fs::remove_file(&natives).unwrap();
        }
        fs::create_dir(&natives).unwrap();
        assert_isolated("directory");
    }

    #[test]
    #[ignore = "requires explicit CATALY_OMP pointing to a trusted installed OMP"]
    fn macos_engine_check_live_omp() {
        let engine = PathBuf::from(
            std::env::var_os("CATALY_OMP")
                .expect("set CATALY_OMP to the absolute, trusted OMP executable"),
        );
        let reply = exchange(&engine, Request::Check);
        assert!(matches!(reply, Reply::Checked), "{reply:?}");
        let reply = exchange(&engine, Request::CheckSetup);
        assert!(matches!(reply, Reply::Checked), "{reply:?}");
        // The real engine receives only diagnostic lifecycle operations.
        exercise_sessions(
            HostLaunch::Workspace { engine: &engine },
            HostRole::Workspace,
            None,
            2,
            1,
        );
    }
}

#[cfg(not(test))]
fn main() {
    use std::io::{self, BufRead, Read, Write};
    use std::net::{Ipv4Addr, UdpSocket};
    use std::os::unix::net::UnixStream;
    use std::path::PathBuf;
    use std::process::{Command, Stdio};
    use std::{env, fs};

    let mut args = env::args();
    let exe = PathBuf::from(args.next().unwrap());
    let args: Vec<_> = args.collect();
    if args == ["--unexpected-child"] {
        return;
    }
    let argument = |flag| {
        args.windows(2)
            .find(|pair| pair[0] == flag)
            .unwrap_or_else(|| panic!("missing argument {flag}"))[1]
            .as_str()
    };
    assert_eq!(argument("--mode"), "rpc-ui");
    assert_eq!(argument("--model"), "cataly-local/offline");
    assert_eq!(env::var("BUN_JSC_useDFGJIT").unwrap(), "0");
    assert!(env::var_os("BUN_JSC_useJIT").is_none());
    for flag in [
        "--offline",
        "--no-tools",
        "--no-session",
        "--no-extensions",
        "--no-skills",
        "--no-rules",
        "--no-context-files",
    ] {
        assert!(args.iter().any(|arg| arg == flag), "missing {flag}");
    }
    assert_eq!(argument("--approval-mode"), "always-ask");
    let session = argument("--session-id");
    assert_eq!(session.len(), 36);
    assert!(session.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-'));

    // Workspace selection and contents stay out of the launch and RPC.
    let project = exe.parent().unwrap().join("project");
    let project_path = project.to_str().unwrap();
    let assert_no_project = |value: &str| {
        assert!(
            !value.contains(project_path) && !value.contains(CANARY),
            "project data reached the worker launch"
        );
    };
    for arg in &args {
        assert_no_project(arg);
    }
    for (key, value) in env::vars() {
        assert_no_project(&key);
        assert_no_project(&value);
        assert!(
            !key.starts_with("CATALY"),
            "launcher state reached the worker"
        );
    }

    // Only an opt-in build binds the exact addon beside OMP, read-only, and
    // points extraction below the executable, where nothing can exist.
    let natives = exe.with_file_name(NATIVES);
    let present = natives.symlink_metadata().is_ok();
    if cfg!(feature = "macos-bundled-omp") && present {
        let extraction = exe.join("natives");
        assert_eq!(
            env::var_os("PI_NATIVES_DIR"),
            Some(extraction.clone().into_os_string())
        );
        assert!(fs::symlink_metadata(extraction).is_err());
        assert_eq!(fs::read(&natives).unwrap(), ADDON);
        assert_denied(fs::File::options().write(true).open(&natives));
    } else {
        assert_eq!(env::var_os("PI_NATIVES_DIR"), None);
        if present {
            assert_denied(fs::File::open(&natives));
        }
    }
    let other = exe.with_file_name(OTHER);
    if other.symlink_metadata().is_ok() {
        assert_denied(fs::File::open(other));
    }

    // This process, not just the trampoline, must inherit the restrictions.
    // OMP's signal driver needs a working anonymous Unix pair, not IP sockets.
    {
        let (mut left, mut right) = UnixStream::pair().unwrap();
        let mut byte = [0];
        left.write_all(b"L").unwrap();
        right.read_exact(&mut byte).unwrap();
        assert_eq!(&byte, b"L");
        right.write_all(b"R").unwrap();
        left.read_exact(&mut byte).unwrap();
        assert_eq!(&byte, b"R");
    }
    assert_denied(UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)));
    assert_denied(std::net::TcpStream::connect_timeout(
        &(Ipv4Addr::LOCALHOST, 1).into(),
        std::time::Duration::from_millis(200),
    ));
    assert_denied(fs::File::open(project.join("canary.txt")));
    assert_denied(fs::File::create(project.join("canary.txt")));
    assert_denied(fs::File::create(project.join("unexpected.txt")));
    assert_denied(
        Command::new(&exe)
            .arg("--unexpected-child")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status(),
    );
    let home = PathBuf::from(env::var_os("HOME").unwrap());
    let workspace = home.join("workspace");
    assert_eq!(env::var_os("TMPDIR").unwrap(), home.as_os_str());
    assert_eq!(env::current_dir().unwrap(), workspace);
    // Keep the witness until EOF: two overlapping peers cannot share a home.
    let scratch = home.join("peer-scratch");
    fs::File::options()
        .write(true)
        .create_new(true)
        .open(&scratch)
        .unwrap()
        .write_all(b"private home is writable")
        .unwrap();

    let fixture = exe.file_name().and_then(|name| name.to_str()).unwrap();
    let setup = matches!(
        fixture,
        "setup-peer" | "fail-setup-ack" | "fail-setup-persistence"
    );
    let profile = setup.then(|| fs::read_to_string(home.join(".omp/agent/models.yml")).unwrap());
    let base_url = profile.as_deref().map(setup_base_url);
    if fixture.starts_with("fail-") {
        if let Some(base_url) = base_url {
            eprintln!(
                "profile={} session={session} baseUrl={base_url}",
                home.display()
            );
        }
        eprintln!(
            "{CANARY} engine={} pid={}",
            exe.display(),
            std::process::id()
        );
    }
    let mut stdout = io::stdout().lock();
    if fixture == "fail-ready" {
        // Distinguish the deliberate failure from EOF caused by a fixture panic.
        writeln!(
            stdout,
            r#"{{"type":"notice","source":"session-persistence","level":"error","message":"{CANARY}"}}"#
        )
        .unwrap();
        return;
    }
    writeln!(
        stdout,
        r#"{{"type":"ready","protocolVersion":1,"maxFrameBytes":1048576}}"#
    )
    .unwrap();
    stdout.flush().unwrap();
    let mut stdin = io::stdin().lock();
    let mut request = String::new();
    let ids: &[&str] = match fixture {
        "check-peer"
        | "fail-state"
        | "fail-drain"
        | "fail-exit"
        | "setup-peer"
        | "fail-setup-ack"
        | "fail-setup-persistence" => &["probe"],
        "session-peer" | "refresh-exit-peer" => &["probe", "state-1"],
        name => panic!("unknown peer fixture: {name}"),
    };
    for &id in ids {
        stdin.read_line(&mut request).unwrap();
        assert_eq!(
            request,
            format!("{{\"type\":\"get_state\",\"id\":\"{id}\"}}\n")
        );
        assert!(
            fs::read_dir(&workspace).unwrap().next().is_none(),
            "project data was staged into the private workspace"
        );
        let response_id = if fixture == "fail-state" { CANARY } else { id };
        write!(
            stdout,
            concat!(
                r#"{{"type":"response","command":"get_state","success":true,"id":"{}","data":{{"#,
                r#""sessionId":"{}","isSettled":true,"isCompacting":false,"isStreaming":false,"#,
                r#""hasPendingAsyncWork":false,"queuedMessageCount":0,"messageCount":0,"dumpTools":[],"#,
                r#""model":{{"provider":"cataly-local","id":"offline""#,
            ),
            response_id,
            session
        )
        .unwrap();
        if let Some(base_url) = base_url {
            write!(
                stdout,
                concat!(
                    r#","api":"openai-completions","baseUrl":"{}","supportsTools":false,"#,
                    r#""cost":{{"input":0,"output":0,"cacheRead":0,"cacheWrite":0}}"#,
                ),
                base_url
            )
            .unwrap();
        }
        writeln!(stdout, "}}}}}}").unwrap();
        stdout.flush().unwrap();
        request.clear();
    }
    if setup && !acknowledge_setup(&mut stdin, &mut stdout, &mut request, fixture) {
        fs::remove_file(scratch).unwrap();
        return;
    }
    let read = stdin.read_line(&mut request).unwrap();
    if fixture == "refresh-exit-peer" && read != 0 {
        // The first refresh succeeds for every worker. Only a second refresh
        // triggers the abnormal exit, so a replacement can refresh and close.
        assert_eq!(request, "{\"type\":\"get_state\",\"id\":\"state-2\"}\n");
        fs::remove_file(scratch).unwrap();
        std::process::exit(13);
    }
    assert_eq!(read, 0, "unexpected RPC: {request:?}");
    fs::remove_file(scratch).unwrap();
    match fixture {
        "fail-drain" => writeln!(stdout, "{CANARY}").unwrap(),
        "fail-exit" => std::process::exit(13),
        "fail-setup-persistence" => writeln!(
            stdout,
            r#"{{"type":"notice","source":"session-persistence","level":"error","message":"{CANARY} {} {session}"}}"#,
            base_url.unwrap()
        )
        .unwrap(),
        _ => {}
    }
}

#[cfg(not(test))]
fn setup_base_url(profile: &str) -> &str {
    // The host emits compact JSON in models.yml. The URL is an unescaped
    // ASCII string; the standalone peer needs no general config parser.
    let (_, url) = profile
        .split_once(r#""baseUrl":""#)
        .expect("missing offline baseUrl");
    let (url, _) = url.split_once('"').expect("unterminated offline baseUrl");
    let nonce = url
        .strip_prefix("http://127.0.0.1:1/")
        .and_then(|suffix| suffix.strip_suffix("/v1"))
        .expect("expected an offline URL with a nonce");
    assert!(
        nonce.len() == 36
            && nonce.bytes().enumerate().all(|(index, byte)| match index {
                8 | 13 | 18 | 23 => byte == b'-',
                _ => byte.is_ascii_hexdigit(),
            }),
        "expected a UUID nonce"
    );
    url
}

#[cfg(not(test))]
fn acknowledge_setup(
    stdin: &mut impl std::io::BufRead,
    stdout: &mut impl std::io::Write,
    request: &mut String,
    fixture: &str,
) -> bool {
    for (id, fields, ack) in [
        ("set_auto_retry", r#","enabled":false"#, ""),
        (
            "set_cache_warming",
            r#","mode":"off""#,
            r#","data":{"mode":"off"}"#,
        ),
        ("set_auto_compaction", r#","enabled":false"#, ""),
        (
            "set_event_filter",
            r#","events":["message_update","message_end"],"messageUpdates":"delta""#,
            r#","data":{"events":["message_update","message_end"],"messageUpdates":"delta"}"#,
        ),
    ] {
        stdin.read_line(request).unwrap();
        assert_eq!(
            *request,
            format!("{{\"type\":\"{id}\",\"id\":\"{id}\"{fields}}}\n")
        );
        request.clear();
        if fixture == "fail-setup-ack" && id == "set_event_filter" {
            return false;
        }
        writeln!(
            stdout,
            r#"{{"type":"response","command":"{id}","id":"{id}","success":true{ack}}}"#
        )
        .unwrap();
        stdout.flush().unwrap();
    }
    true
}

#[cfg(not(test))]
fn assert_denied<T: std::fmt::Debug>(result: std::io::Result<T>) {
    assert!(
        matches!(&result, Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied),
        "expected Seatbelt permission denial, got {result:?}"
    );
}
