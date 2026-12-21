//! Private companion to cataly-tern. Never enter the standalone OMP launcher.
use std::process::ExitCode;

fn main() -> ExitCode {
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if std::env::args_os()
        .skip(1)
        .eq(["connect", cataly_protocol::HostRole::Files.argument()])
        && cataly_host::connect_files().is_ok()
    {
        return ExitCode::SUCCESS;
    }
    ExitCode::from(2)
}
