//! Replay never starts OMP. Live probes never send prompts or project commands.

#[cfg(any(target_os = "linux", target_os = "macos"))]
mod ipc;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod payload;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod probe;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod project;
mod rpc;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod tern;

use std::env;
use std::io::{self, BufRead, Read, Write};
use std::process::ExitCode;

use cataly_core::{Connection, Observation, Outcome, Snapshot, Storage};
use rpc::Signal;

const MAX_FRAME_BYTES: u64 = 1 << 20; // v1 includes the newline

fn replay(mut input: impl BufRead, session: &str, request: &str) -> Snapshot {
    let mut state = Observation::default();
    let mut ready = false;
    let mut bound = false;
    let mut answered = false;
    let mut line = Vec::new();
    loop {
        line.clear();
        match input
            .by_ref()
            .take(MAX_FRAME_BYTES)
            .read_until(b'\n', &mut line)
        {
            Ok(0) => break,
            Ok(_) if line.last() == Some(&b'\n') => {}
            Ok(n) if n < MAX_FRAME_BYTES as usize => break, // EOF during a frame
            _ => {
                state.invalidate();
                break;
            }
        }
        match rpc::decode(&line, session, rpc::Expected::Replay(request)) {
            Ok(Signal::Ready) if !ready => ready = true,
            Ok(Signal::Session) if ready => {
                if !bound {
                    state.connected();
                    bound = true;
                }
            }
            Ok(Signal::Finished(result)) if bound && !answered => {
                answered = true;
                state.completed(result);
            }
            Ok(Signal::Unresolved) if bound && !answered => answered = true,
            Ok(Signal::StorageFailed) => state.storage_failed(),
            Ok(Signal::Ignore) if ready => {}
            _ => {
                state.invalidate();
                break;
            }
        }
    }
    state.disconnect();
    state.snapshot()
}

/// `cataly-tern files`: one window's read-only Files view over stdin and
/// stdout, reading the project in this process without any other host.
#[cfg(any(target_os = "linux", target_os = "macos"))]
pub fn tern_files() -> io::Result<()> {
    tern::serve(io::stdin().lock(), io::BufWriter::new(io::stdout().lock()))
}

/// Run the standalone CLI, including diagnostics and isolated local workers.
pub fn run() -> ExitCode {
    let mut args = env::args_os().skip(1);
    let mut mode = args.next();
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if mode.as_deref() == Some("capabilities".as_ref()) {
        let schema = match args.next().as_deref() {
            None => 1,
            Some(flag) if flag == "--schema" => {
                let value = args.next();
                match value.as_deref().and_then(std::ffi::OsStr::to_str) {
                    Some("2") if args.next().is_none() => 2,
                    Some("3") if args.next().is_none() => 3,
                    _ => return ExitCode::from(2),
                }
            }
            _ => return ExitCode::from(2),
        };
        return ipc::capabilities::cli(schema);
    }
    let connect = mode.as_deref() == Some("connect".as_ref());
    if connect {
        mode = args.next();
        if !matches!(
            mode.as_deref().and_then(|s| s.to_str()),
            Some(
                "files"
                    | "engine"
                    | "sessions"
                    | "workspace"
                    | "local"
                    | "local-history"
                    | "recovery"
            )
        ) {
            return ExitCode::from(2);
        }
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if let Some(action @ ("backup-records" | "verify-records" | "restore-records")) =
        mode.as_deref().and_then(|s| s.to_str())
    {
        return probe::local::snapshot::cli(action, args);
    }
    let first = args.next();
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if mode.as_deref() == Some("inspect-hub".as_ref()) {
        return match (first.as_deref().and_then(|s| s.to_str()), args.next()) {
            (Some(area), None) => probe::hub::cli(area),
            _ => ExitCode::from(2),
        };
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if mode.as_deref() == Some("inspect-check".as_ref()) {
        let Some(path) = first.as_deref().filter(|_| args.next().is_none()) else {
            return ExitCode::from(2);
        };
        return match probe::local::inspect_check(std::path::Path::new(path)) {
            Ok(true) => ExitCode::SUCCESS,
            Ok(false) => ExitCode::FAILURE,
            Err(_) => {
                eprintln!("inspect-check: Storage retry=never");
                ExitCode::from(2)
            }
        };
    }
    #[cfg(target_os = "linux")]
    if let Some(action @ ("check-copy" | "snapshot-worker")) =
        mode.as_deref().and_then(|s| s.to_str())
    {
        return probe::local::check::cli(action, first, args);
    }
    #[cfg(target_os = "linux")]
    if mode.as_deref() == Some("own-review-home".as_ref()) && first.is_none() {
        return if probe::local::own_home().is_ok() {
            ExitCode::SUCCESS
        } else {
            ExitCode::from(2)
        };
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if let Some(
        action @ ("transcript" | "branches" | "excerpts" | "review-transcript" | "review-excerpts"),
    ) = mode.as_deref().and_then(|s| s.to_str())
    {
        let Some(path) = first.and_then(|p| p.into_string().ok()) else {
            return ExitCode::from(2);
        };
        let leaf = match args.next() {
            Some(s) => match s.into_string() {
                Ok(s) => Some(s),
                Err(_) => return ExitCode::from(2),
            },
            None => None,
        };
        if args.next().is_some() {
            return ExitCode::from(2);
        }
        let request = match action {
            "branches" if leaf.is_none() => cataly_protocol::Request::ListBranches { path },
            "review-transcript" if leaf.is_none() => {
                cataly_protocol::Request::OpenReviewTranscript { path }
            }
            "review-excerpts" if leaf.is_none() => {
                cataly_protocol::Request::OpenReviewExcerpts { path }
            }
            "transcript" => cataly_protocol::Request::OpenTranscript { path, leaf },
            "excerpts" => cataly_protocol::Request::OpenExcerpts { path, leaf },
            _ => return ExitCode::from(2),
        };
        return match ipc::windows::inspect(request) {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => {
                eprintln!("{action}: {} retry=never", error.kind());
                ExitCode::from(2)
            }
        };
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if mode.as_deref() == Some("inspect-records".as_ref())
        && args.next().is_none()
        && let Some(path) = first.as_deref().map(std::path::Path::new)
    {
        return match probe::local::inspect_records(path) {
            Ok(true) => ExitCode::SUCCESS,
            Ok(false) => ExitCode::from(2),
            Err(e) => {
                let state = if e.kind() == io::ErrorKind::FileTooLarge {
                    "capacity"
                } else {
                    "unavailable"
                };
                eprintln!("state={state} retry=never");
                ExitCode::from(2)
            }
        };
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if mode.as_deref() == Some("inspect-apply".as_ref())
        && args.next().is_none()
        && let Some(path) = first.as_deref().map(std::path::Path::new)
    {
        return match probe::local::inspect_apply(path) {
            Ok(true) => ExitCode::SUCCESS,
            Ok(false) => ExitCode::from(2),
            Err(e) => {
                let state = match e.kind() {
                    io::ErrorKind::NotFound => "record-missing",
                    io::ErrorKind::WouldBlock => "busy",
                    io::ErrorKind::InvalidData => "invalid",
                    _ => "unavailable",
                };
                eprintln!("state={state} retry=never");
                ExitCode::from(2)
            }
        };
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if mode.as_deref() == Some("inspect-review".as_ref())
        && args.next().is_none()
        && let Some(path) = first.as_deref().map(std::path::Path::new)
    {
        return match probe::local::inspect(path) {
            Ok(true) => ExitCode::SUCCESS,
            Ok(false) => ExitCode::from(2),
            Err(_) => {
                eprintln!("state=unavailable send=unknown retry=never");
                ExitCode::from(2)
            }
        };
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if mode.as_deref() == Some("read-review".as_ref())
        && args.next().is_none()
        && let Some(path) = first.as_deref().map(std::path::Path::new)
    {
        return match probe::local::recover(path) {
            Ok(text) => {
                let mut out = io::stdout().lock();
                if serde_json::to_writer(&mut out, &text).is_ok() && writeln!(out).is_ok() {
                    ExitCode::SUCCESS
                } else {
                    ExitCode::from(2)
                }
            }
            Err(e) => {
                eprintln!("read-review: {e:?} retry=never");
                ExitCode::from(2)
            }
        };
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if let Some(action @ ("review" | "review-bundle")) = mode.as_deref().and_then(|s| s.to_str()) {
        use project::review::Mode;
        let mode = if action == "review" {
            Mode::Compare
        } else {
            Mode::Bundle
        };
        return project::review::cli(first, args, mode);
    }
    #[cfg(all(target_os = "macos", feature = "macos-local"))]
    if let Some(action @ ("own-local-home" | "local-worker")) =
        mode.as_deref().and_then(|s| s.to_str())
    {
        let result = (|| {
            let engine = first.as_deref().map(std::path::Path::new)?;
            let session = args.next()?;
            let model = args.next()?;
            let destination = args.next()?.to_str()?.parse::<u16>().ok()?;
            let (session, model) = (session.to_str()?, model.to_str()?);
            match (action, args.next()) {
                ("own-local-home", None) => {
                    probe::local::own_home(engine, session, model, destination).ok()
                }
                ("local-worker", Some(port)) if args.next().is_none() => {
                    let port = port.to_str()?.parse::<u16>().ok()?;
                    probe::darwin::local_exec(engine, session, model, port, destination).ok()
                }
                _ => None,
            }
        })();
        return if result.is_some() {
            ExitCode::SUCCESS
        } else {
            ExitCode::from(2)
        };
    }
    #[cfg(any(target_os = "linux", feature = "macos-local"))]
    if let Some(
        action @ ("review-local" | "local-worker" | "archive-worker" | "draft-worker"
        | "resume-worker" | "local" | "local-history"),
    ) = mode.as_deref().and_then(|s| s.to_str())
    {
        #[cfg(target_os = "linux")]
        use project::review::Mode;
        use std::path::Path;
        #[cfg(target_os = "macos")]
        if !connect || action != "local" {
            return ExitCode::from(2);
        }
        let (Some(first), Some(second), Some(port), Some(model)) =
            (first, args.next(), args.next(), args.next())
        else {
            return ExitCode::from(2);
        };
        let (Some(port), Some(model)) = (port.to_str(), model.to_str()) else {
            return ExitCode::from(2);
        };
        #[cfg(target_os = "linux")]
        let profile = match action {
            "local-worker" => Some(probe::Profile::Ephemeral),
            "archive-worker" => Some(probe::Profile::Archive),
            "resume-worker" => Some(probe::Profile::Resume),
            "draft-worker" => Some(probe::Profile::Draft),
            _ => None,
        };
        #[cfg(target_os = "linux")]
        if let Some(profile) = profile {
            if let Some(other) = args.next().and_then(|s| s.to_str()?.parse().ok())
                && let Some(session) = second.to_str()
                && args.next().is_none()
            {
                let _ =
                    probe::local::worker(Path::new(&first), session, port, model, other, profile);
            }
            return ExitCode::from(2);
        }
        let target =
            match probe::local::Target::new(Path::new(&first), Path::new(&second), port, model) {
                Ok(target) => target,
                Err(error) => {
                    eprintln!("review-local: {error:?}");
                    return ExitCode::from(2);
                }
            };
        if matches!(action, "local" | "local-history") {
            if let Some(records) = args.next().map(std::path::PathBuf::from)
                && records.is_absolute()
                && args.next().is_none()
            {
                #[cfg(target_os = "linux")]
                let target = {
                    let mut target = target;
                    if action == "local-history" {
                        target.archive = Some(records.clone());
                    }
                    target
                };
                if ipc::serve(ipc::Role::Local(target, &records), connect).is_ok() {
                    return ExitCode::SUCCESS;
                }
            }
            return ExitCode::from(2);
        }
        #[cfg(target_os = "linux")]
        return project::review::cli(args.next(), args, Mode::Local(target));
        #[cfg(target_os = "macos")]
        return ExitCode::from(2);
    }
    let second = args.next();
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if mode.as_deref() == Some("inspect-cancel".as_ref())
        && second.is_none()
        && let Some(path) = first.as_deref().map(std::path::Path::new)
    {
        return match probe::receipt::inspect(path) {
            Ok(true) => ExitCode::SUCCESS,
            Ok(false) => ExitCode::from(2),
            Err(_) => {
                eprintln!("state=unavailable send=unknown retry=never");
                ExitCode::from(2)
            }
        };
    }
    #[cfg(target_os = "linux")]
    let receipt = second.as_deref().map(std::path::Path::new);
    #[cfg(all(target_os = "macos", feature = "macos-probe"))]
    if mode.as_deref() == Some("diagnostic-exec".as_ref()) {
        if let (Some(engine), Some(session), None) = (
            first.as_deref().map(std::path::Path::new),
            second.as_deref().and_then(|s| s.to_str()),
            args.next(),
        ) {
            let _ = probe::darwin::exec(engine, session);
        }
        return ExitCode::from(2);
    }
    #[cfg(target_os = "linux")]
    if let Some(launcher @ ("session-exec" | "workspace-exec")) =
        mode.as_deref().and_then(|s| s.to_str())
    {
        if let Some(engine) = first.as_deref().map(std::path::Path::new)
            && engine.is_absolute()
            && let Some(id) = second.as_deref().and_then(|s| s.to_str())
            && args.next().is_none()
        {
            probe::sessions::exec(engine, id, launcher == "workspace-exec");
        }
        return ExitCode::from(2);
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if let Some(role) = mode.as_deref().and_then(|s| s.to_str())
        && matches!(
            role,
            "files" | "engine" | "sessions" | "workspace" | "recovery"
        )
    {
        use ipc::Role;
        let path = first.as_deref().map(std::path::Path::new);
        let service = match (role, path, second.is_none()) {
            ("files", None, true) => return service_exit(ipc::serve_files(connect)),
            ("recovery", Some(path), true) if connect && path.is_absolute() => Role::Recovery(path),
            #[cfg(all(target_os = "macos", feature = "macos-probe"))]
            ("engine", Some(path), true) if connect && path.is_absolute() => {
                Role::Engine(path, None)
            }
            #[cfg(target_os = "linux")]
            ("engine", Some(path), _)
                if path.is_absolute()
                    && receipt.is_none_or(std::path::Path::is_absolute)
                    && args.next().is_none() =>
            {
                Role::Engine(path, receipt)
            }
            #[cfg(any(target_os = "linux", feature = "macos-probe"))]
            ("sessions", Some(path), true)
                if path.is_absolute() && (connect || cfg!(target_os = "linux")) =>
            {
                Role::Sessions(path)
            }
            #[cfg(any(target_os = "linux", feature = "macos-probe"))]
            ("workspace", Some(path), true)
                if path.is_absolute() && (connect || cfg!(target_os = "linux")) =>
            {
                Role::Workspace(path)
            }
            _ => return ExitCode::from(2),
        };
        return service_exit(ipc::serve(service, connect));
    }
    #[cfg(all(target_os = "macos", feature = "macos-probe"))]
    if mode.as_deref() == Some("probe".as_ref())
        && second.is_none()
        && let Some(engine) = first
            .as_deref()
            .map(std::path::Path::new)
            .filter(|p| p.is_absolute())
    {
        return match probe::status(engine) {
            Ok(()) => report_idle(),
            Err((fault, stage)) => {
                eprintln!("probe: {fault:?} stage={stage}");
                ExitCode::from(2)
            }
        };
    }
    #[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
    if mode.as_deref() == Some("probe-setup".as_ref()) {
        let Some(engine) = first
            .as_deref()
            .map(std::path::Path::new)
            .filter(|p| p.is_absolute() && second.is_none() && args.next().is_none())
        else {
            return ExitCode::from(2);
        };
        return match probe::setup::check(engine) {
            Ok(()) => {
                if writeln!(
                    io::stdout().lock(),
                    "rpc-ui=verified setup=acknowledged prompt=not-sent shutdown=confirmed"
                )
                .is_ok()
                {
                    ExitCode::SUCCESS
                } else {
                    ExitCode::FAILURE
                }
            }
            Err((fault, stage)) => {
                eprintln!("probe-setup: {fault:?} stage={stage}");
                ExitCode::from(2)
            }
        };
    }
    #[cfg(target_os = "linux")]
    if let Some(live) = match mode.as_deref().and_then(|s| s.to_str()) {
        Some("probe") if receipt.is_none() => Some(probe::Mode::Status),
        Some("probe-cancel") if receipt.is_none_or(std::path::Path::is_absolute) => {
            Some(probe::Mode::Cancel(receipt))
        }
        _ => None,
    } && args.next().is_none()
        && let Some(engine) = first
            .as_deref()
            .map(std::path::Path::new)
            .filter(|p| p.is_absolute())
    {
        return match probe::run(engine, live) {
            Ok(()) => {
                let report = match live {
                    probe::Mode::Status => return report_idle(),
                    probe::Mode::Cancel(_) => {
                        "rpc-ui=verified session=ephemeral abort=acknowledged outcome=Cancelled shutdown=confirmed"
                    }
                };
                if writeln!(io::stdout().lock(), "{report}").is_ok() {
                    ExitCode::SUCCESS
                } else {
                    ExitCode::FAILURE
                }
            }
            Err(message) => {
                eprintln!("probe: {message}");
                ExitCode::from(2)
            }
        };
    }
    let ids = first
        .as_deref()
        .and_then(|s| s.to_str())
        .zip(second.as_deref().and_then(|r| r.to_str()));
    let Some((session, request)) = ids.filter(|(s, r)| {
        mode.as_deref() == Some("replay".as_ref())
            && !s.is_empty()
            && !r.is_empty()
            && args.next().is_none()
    }) else {
        eprintln!("usage: cataly-host replay <session-id> <bash-id> < capture.jsonl");
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        eprintln!(
            "       cataly-host capabilities\n       cataly-host review|review-bundle /absolute/project file [file ...]"
        );
        #[cfg(target_os = "linux")]
        eprintln!(
            "       cataly-host check-copy /project /tool /private/receipt.check file ... -- [args ...]"
        );
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        eprintln!(
            "       cataly-host transcript|branches|excerpts /private/session.jsonl [leaf]\n       cataly-host review-transcript|review-excerpts /private/session.review\n       cataly-host inspect-records /private/records\n       cataly-host inspect-review|read-review /private/session.review\n       cataly-host inspect-apply /private/session.apply\n       cataly-host inspect-check /private/receipt"
        );
        #[cfg(target_os = "linux")]
        eprintln!(
            "       cataly-host review-local /absolute/sandlock /absolute/omp port model /absolute/project file [file ...]"
        );
        #[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
        eprintln!(
            "       cataly-host probe /absolute/path/to/omp\n       cataly-host probe-setup /absolute/path/to/omp"
        );
        #[cfg(target_os = "linux")]
        eprintln!("       cataly-host probe-cancel /absolute/path/to/omp [/private/new-receipt]");
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        eprintln!("       cataly-host inspect-cancel /private/receipt");
        return ExitCode::from(2);
    };
    let s = replay(io::stdin().lock(), session, request);
    if writeln!(
        io::stdout().lock(),
        "connection={:?} execution={:?} outcome={:?} storage={:?}",
        s.connection,
        s.execution,
        s.outcome,
        s.storage
    )
    .is_err()
    {
        return ExitCode::FAILURE;
    }
    if s.connection == Connection::NeedsReview
        || s.outcome == Outcome::Unknown
        || s.storage == Storage::Failed
    {
        ExitCode::from(2)
    } else if s.outcome == Outcome::Succeeded {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn service_exit(result: io::Result<()>) -> ExitCode {
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::from(2),
    }
}

#[cfg(any(target_os = "linux", all(target_os = "macos", feature = "macos-probe")))]
fn report_idle() -> ExitCode {
    if writeln!(
        io::stdout().lock(),
        "rpc-ui=verified session=ephemeral idle=true shutdown=confirmed"
    )
    .is_ok()
    {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}

#[cfg(test)]
mod tests;
