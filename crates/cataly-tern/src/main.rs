//! Private helper of the Cataly Tern plugin: `cataly-tern files` bridges one
//! window's Files view to one read-only `cataly-files` launched as
//! `HostLaunch::Files`. Commands arrive as JSON lines on stdin, the first one
//! carrying the project root; one state snapshot line answers each command.
//! No shell, PATH lookup or filesystem access of its own. Stdin EOF shuts the
//! host down and ends this process.

mod files;

use cataly_protocol::HostLaunch;
use std::io::{self, BufWriter};
use std::process::ExitCode;

fn main() -> ExitCode {
    let mut args = std::env::args_os().skip(1);
    if args.next().is_none_or(|mode| mode != "files") || args.next().is_some() {
        return ExitCode::from(2);
    }
    // Only the host packaged beside this executable, never one named by input.
    let launch = || {
        let host = std::env::current_exe()?.with_file_name("cataly-files");
        HostLaunch::Files.spawn(&host)
    };
    match files::serve(
        io::stdin().lock(),
        BufWriter::new(io::stdout().lock()),
        launch,
    ) {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::FAILURE,
    }
}
