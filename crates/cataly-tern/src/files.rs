//! One Files view over one read-only host connection. Commands run strictly
//! in order, one host call at a time (two only when opening), with no
//! retries. The host owns every path check, bound and file read; this state
//! keeps only what the view shows plus the host's cursor and baseline ids.

use cataly_protocol::{Entry, Fault, Reply, Request, SpawnedHost};
use serde::{Deserialize, Serialize, Serializer};
use std::io::{self, BufRead, ErrorKind, Read, Write};

/// One command line: a host-bounded 4 KiB path even if fully JSON-escaped.
const MAX_COMMAND: usize = 32 * 1024;

const NO_HOST: &str = "파일 호스트를 시작할 수 없습니다";
const DISCONNECTED: &str = "파일 호스트 연결이 끊겼습니다 · 다시 열어 주세요";
const CHANGED: &str = "경로 또는 내용이 바뀌었습니다 · 다시 열어 주세요";
const PIN_CHANGED: &str = "고정 이후 경로가 바뀌어 비교할 수 없습니다 · 고정을 해제해 주세요";
const NO_MORE: &str = "더 볼 항목이 없습니다";
const NO_PAGE: &str = "넘길 페이지가 없습니다";
const PINNED: &str = "이미 고정한 파일이 있습니다 · 먼저 해제해 주세요";
const NO_PIN: &str = "고정한 파일이 없습니다";

pub(crate) trait Host {
    fn call(&mut self, request: Request) -> io::Result<Reply>;
    /// Closes the connection and reaps the host.
    fn close(self);
}

impl Host for SpawnedHost {
    fn call(&mut self, request: Request) -> io::Result<Reply> {
        self.connection.call(request)
    }

    fn close(self) {
        // The exit status is not an operation result; nothing is left to report.
        let _ = self.shutdown();
    }
}

/// `{"open":"/abs"}` first and once, then `{"list":"rel"}`, `"more"`,
/// `{"preview":"rel"}`, `"next"`, `"prev"`, `{"pin":"rel"}`, `"compare"`
/// and `"release"`.
#[derive(Deserialize, Debug)]
#[serde(rename_all = "lowercase")]
enum Command {
    Open(String),
    List(String),
    More,
    Preview(String),
    Next,
    Prev,
    Pin(String),
    Compare,
    Release,
}

/// The snapshot written after each command. `page` counts directory pages
/// from 1, so a value above 1 means earlier pages are no longer shown.
#[derive(Serialize, Default)]
struct State {
    dir: String,
    entries: Vec<Entry>,
    #[serde(rename = "more", serialize_with = "present")]
    next: Option<u64>,
    page: u32,
    skipped: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<&'static str>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    disconnected: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pin: Option<Pin>,
    #[serde(skip_serializing_if = "Option::is_none")]
    view: Option<View>,
}

fn present<S: Serializer>(next: &Option<u64>, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_bool(next.is_some())
}

struct Pin {
    path: String,
    baseline: u64,
}

impl Serialize for Pin {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.path)
    }
}

/// One host page of at most `MAX_TEXT` bytes, already validated as UTF-8.
#[derive(Serialize)]
struct View {
    path: String,
    text: String,
    diff: bool,
    offset: u64,
    total: u64,
    #[serde(skip)]
    cursor: u64,
}

struct Session<H> {
    host: Option<H>,
    state: State,
}

pub(crate) fn serve<H: Host>(
    mut input: impl BufRead,
    mut output: impl Write,
    launch: impl FnOnce() -> io::Result<H>,
) -> io::Result<()> {
    let mut session = Session {
        host: None,
        state: State::default(),
    };
    let result = session.run(&mut input, &mut output, launch);
    if let Some(host) = session.host.take() {
        host.close();
    }
    result
}

/// `false` at EOF. An oversized or unterminated line is not a command.
fn read_command(input: &mut impl BufRead, line: &mut Vec<u8>) -> io::Result<bool> {
    line.clear();
    input
        .by_ref()
        .take(MAX_COMMAND as u64 + 1)
        .read_until(b'\n', line)?;
    match line.pop() {
        None => Ok(false),
        Some(b'\n') => Ok(true),
        Some(_) => Err(ErrorKind::InvalidData.into()),
    }
}

impl<H: Host> Session<H> {
    fn run(
        &mut self,
        input: &mut impl BufRead,
        output: &mut impl Write,
        launch: impl FnOnce() -> io::Result<H>,
    ) -> io::Result<()> {
        let mut launch = Some(launch);
        let mut line = Vec::new();
        while !self.state.disconnected && read_command(input, &mut line)? {
            match serde_json::from_slice(&line)? {
                Command::Open(root) => {
                    let launch = launch.take().ok_or(ErrorKind::InvalidData)?;
                    self.open(launch(), root);
                }
                _ if self.host.is_none() => return Err(ErrorKind::InvalidData.into()),
                command => self.apply(command),
            }
            serde_json::to_writer(&mut *output, &self.state)?;
            output.write_all(b"\n")?;
            output.flush()?;
        }
        Ok(())
    }

    fn open(&mut self, host: io::Result<H>, root: String) {
        let Ok(host) = host else {
            self.state.disconnected = true;
            self.state.error = Some(NO_HOST);
            return;
        };
        self.host = Some(host);
        // The opening listing cannot be continued; show a resumable page instead.
        match self.call(Request::Open { path: root }) {
            Ok(Reply::Listing { .. }) => self.list(String::new()),
            Ok(_) => self.protocol(),
            Err(fault) => self.fault(fault, CHANGED),
        }
    }

    fn apply(&mut self, command: Command) {
        self.state.error = None;
        match command {
            Command::Open(_) => unreachable!("serve opens the project"),
            Command::List(dir) => self.list(dir),
            Command::More => self.more(),
            Command::Preview(path) => self.preview(path),
            Command::Next => self.turn(true),
            Command::Prev => self.turn(false),
            Command::Pin(path) => self.pin(path),
            Command::Compare => self.compare(),
            Command::Release => self.release(),
        }
    }

    /// A host-reported fault keeps the stream; any failed exchange ends it.
    fn call(&mut self, request: Request) -> Result<Reply, Fault> {
        let host = self.host.as_mut().ok_or(Fault::Exited)?;
        match host.call(request) {
            Ok(Reply::Error(fault)) => Err(fault),
            Ok(reply) => Ok(reply),
            Err(_) => {
                self.state.disconnected = true;
                Err(Fault::Exited)
            }
        }
    }

    /// A reply the protocol accepted but this request never asks for. Nothing
    /// from a host that broke the exchange stays on screen.
    fn protocol(&mut self) {
        self.state.disconnected = true;
        self.state.view = None;
        self.fault(Fault::Protocol, CHANGED);
    }

    /// Never leaves a comparison on screen next to an error.
    fn fault(&mut self, fault: Fault, changed: &'static str) {
        if self.state.view.as_ref().is_some_and(|view| view.diff) {
            self.state.view = None;
        }
        self.state.error = Some(if self.state.disconnected {
            DISCONNECTED
        } else {
            match fault {
                Fault::Changed => changed,
                Fault::NotText => "UTF-8 텍스트 파일만 볼 수 있습니다",
                Fault::TooLarge => "파일이 너무 크거나 한 줄이 4 KiB를 넘습니다",
                Fault::Missing => "파일 또는 폴더가 없습니다",
                Fault::InvalidPath => "열 수 없는 경로입니다",
                Fault::Unsupported => "지원하지 않는 파일 형식 또는 시스템입니다",
                Fault::Busy => "다른 비교가 진행 중입니다",
                _ => "파일 또는 폴더를 열 수 없습니다",
            }
        });
    }

    fn show(
        &mut self,
        dir: String,
        entries: Vec<Entry>,
        next: Option<u64>,
        skipped: bool,
        page: u32,
    ) {
        let state = &mut self.state;
        (
            state.dir,
            state.entries,
            state.next,
            state.skipped,
            state.page,
        ) = (dir, entries, next, skipped, page);
        state.view = None;
    }

    fn list(&mut self, dir: String) {
        // Starting a stream ends the host's previous one, even on failure.
        self.state.next = None;
        match self.call(Request::DirectoryPage { dir, cursor: None }) {
            Ok(Reply::DirectoryPage {
                dir,
                entries,
                next,
                skipped,
                ..
            }) => self.show(dir, entries, next, skipped, 1),
            Ok(_) => self.protocol(),
            Err(fault) => self.fault(fault, CHANGED),
        }
    }

    /// Replaces the visible page; the host keeps no earlier one either.
    fn more(&mut self) {
        let Some(cursor) = self.state.next.take() else {
            self.state.error = Some(NO_MORE);
            return;
        };
        let request = Request::DirectoryPage {
            dir: self.state.dir.clone(),
            cursor: Some(cursor),
        };
        match self.call(request) {
            Ok(Reply::DirectoryPage {
                dir,
                entries,
                next,
                skipped,
                ..
            }) => {
                let page = self.state.page.saturating_add(1);
                self.show(dir, entries, next, skipped, page);
            }
            Ok(_) => self.protocol(),
            Err(fault) => self.fault(fault, CHANGED),
        }
    }

    fn preview(&mut self, path: String) {
        match self.call(Request::Preview { path }) {
            Ok(Reply::Preview {
                path,
                text,
                offset,
                total,
                cursor,
            }) => {
                self.state.view = Some(View {
                    path,
                    text,
                    diff: false,
                    offset,
                    total,
                    cursor,
                });
            }
            Ok(_) => self.protocol(),
            Err(fault) => {
                self.state.view = None;
                self.fault(fault, CHANGED);
            }
        }
    }

    fn turn(&mut self, forward: bool) {
        let Some(cursor) = self
            .state
            .view
            .as_ref()
            .filter(|v| {
                !v.diff
                    && if forward {
                        v.offset + (v.text.len() as u64) < v.total
                    } else {
                        v.offset > 0
                    }
            })
            .map(|v| v.cursor)
        else {
            self.state.error = Some(NO_PAGE);
            return;
        };
        match self.call(Request::Page { cursor, forward }) {
            // The protocol cannot know which file this cursor selected.
            Ok(Reply::Preview { path, .. })
                if self.state.view.as_ref().is_none_or(|v| v.path != path) =>
            {
                self.protocol();
            }
            Ok(Reply::Preview {
                path,
                text,
                offset,
                total,
                cursor,
            }) => {
                self.state.view = Some(View {
                    path,
                    text,
                    diff: false,
                    offset,
                    total,
                    cursor,
                });
            }
            Ok(_) => self.protocol(),
            Err(fault) => {
                // Only a changed file ends the host's selection; another
                // fault leaves the shown page turnable again.
                if fault == Fault::Changed {
                    self.state.view = None;
                }
                self.fault(fault, CHANGED);
            }
        }
    }

    fn pin(&mut self, path: String) {
        if self.state.pin.is_some() {
            self.state.error = Some(PINNED);
            return;
        }
        match self.call(Request::BaselineFile { path }) {
            Ok(Reply::FileBaseline { baseline, path, .. }) => {
                self.state.pin = Some(Pin { path, baseline });
            }
            Ok(_) => self.protocol(),
            Err(fault) => self.fault(fault, CHANGED),
        }
    }

    /// A failed comparison keeps the pin and never captures a new one.
    fn compare(&mut self) {
        let Some(baseline) = self.state.pin.as_ref().map(|pin| pin.baseline) else {
            self.state.error = Some(NO_PIN);
            return;
        };
        match self.call(Request::CompareFile { baseline }) {
            // The protocol cannot know which file this baseline captured.
            Ok(Reply::Preview { path, .. })
                if self.state.pin.as_ref().is_none_or(|pin| pin.path != path) =>
            {
                self.protocol();
            }
            Ok(Reply::Preview {
                path,
                text,
                total,
                cursor,
                ..
            }) => {
                self.state.view = Some(View {
                    path,
                    text,
                    diff: true,
                    offset: 0,
                    total,
                    cursor,
                });
            }
            Ok(_) => self.protocol(),
            Err(fault) => {
                self.state.view = None;
                self.fault(fault, PIN_CHANGED);
            }
        }
    }

    fn release(&mut self) {
        let Some(baseline) = self.state.pin.as_ref().map(|pin| pin.baseline) else {
            self.state.error = Some(NO_PIN);
            return;
        };
        match self.call(Request::ReleaseFile { baseline }) {
            // `Changed`: the host holds no such baseline, so nothing is pinned.
            Ok(Reply::Released) | Err(Fault::Changed) => {
                self.state.pin = None;
                if self.state.view.as_ref().is_some_and(|view| view.diff) {
                    self.state.view = None;
                }
            }
            Ok(_) => self.protocol(),
            Err(fault) => self.fault(fault, CHANGED),
        }
    }
}

#[cfg(test)]
mod tests;
