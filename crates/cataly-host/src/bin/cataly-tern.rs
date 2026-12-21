//! Private helper of the Cataly Tern plugin: `cataly-tern files` serves one
//! window's read-only Files view. Commands arrive as JSON lines on stdin, the
//! first one carrying the project root; one state snapshot line answers each
//! command. No shell, PATH lookup, child process or write of its own, and it
//! never enters the standalone launcher. Stdin EOF ends this process.
use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args = std::env::args_os().skip(1);
    if args.next().is_none_or(|mode| mode != "files") || args.next().is_some() {
        return ExitCode::from(2);
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if cataly_host::tern_files().is_ok() {
        return ExitCode::SUCCESS;
    }
    ExitCode::FAILURE
}
