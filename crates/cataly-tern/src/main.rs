//! Private, read-only file worker for one Cataly window. The project root
//! arrives on stdin, never in argv. No launcher, shell or socket endpoint.
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod project;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod tern;

use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args = std::env::args_os().skip(1);
    if args.next().is_none_or(|mode| mode != "files") || args.next().is_some() {
        return ExitCode::from(2);
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    {
        use std::io::{self, BufWriter};
        if tern::serve(io::stdin().lock(), BufWriter::new(io::stdout().lock())).is_ok() {
            return ExitCode::SUCCESS;
        }
    }
    ExitCode::FAILURE
}
