//! `cataly-tern files`: one window's read-only Files view. Commands arrive as
//! JSON lines, the first one carrying the project root; one state snapshot
//! line answers each command. Commands run strictly in order against the one
//! `Project` this process opened, with no retries and no other host. The
//! project owns every path check, bound and file read; this state keeps only
//! what the view shows plus the project's cursor and baseline ids.

use crate::project::Project;
use cataly_protocol::{Entry, Fault, Reply};
use serde::{Deserialize, Serialize, Serializer};
use std::io::{self, BufRead, ErrorKind, Read, Write};

/// One command line: a 4 KiB project path even if fully JSON-escaped.
const MAX_COMMAND: usize = 32 * 1024;

const DISCONNECTED: &str = "파일 호스트 연결이 끊겼습니다 · 다시 열어 주세요";
const CHANGED: &str = "경로 또는 내용이 바뀌었습니다 · 다시 열어 주세요";
const PIN_CHANGED: &str = "고정 이후 경로가 바뀌어 비교할 수 없습니다 · 고정을 해제해 주세요";
const NO_MORE: &str = "더 볼 항목이 없습니다";
const NO_PAGE: &str = "넘길 페이지가 없습니다";
const PINNED: &str = "이미 고정한 파일이 있습니다 · 먼저 해제해 주세요";
const NO_PIN: &str = "고정한 파일이 없습니다";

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

/// One page of at most `MAX_TEXT` bytes, already validated as UTF-8.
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

/// The file views a command reads.
enum ViewRead {
    Preview(String),
    Turn { cursor: u64, forward: bool },
    Compare(u64),
}

struct Session {
    /// Set only by a successful open, and dropped for good once the view
    /// broke: nothing can open or read another path afterwards.
    project: Option<Project>,
    opened: bool,
    /// The id of the next project call. Never reused, even after a failure,
    /// so no stale cursor or baseline can match a later one.
    next: u64,
    state: State,
}

pub(crate) fn serve(mut input: impl BufRead, mut output: impl Write) -> io::Result<()> {
    Session::new().run(&mut input, &mut output)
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

impl Session {
    fn new() -> Self {
        Self {
            project: None,
            opened: false,
            next: 1,
            state: State::default(),
        }
    }

    fn run(&mut self, input: &mut impl BufRead, output: &mut impl Write) -> io::Result<()> {
        let mut line = Vec::new();
        while !self.state.disconnected && read_command(input, &mut line)? {
            match (serde_json::from_slice(&line)?, self.opened) {
                (Command::Open(root), false) => {
                    self.opened = true;
                    self.open(&root);
                }
                (Command::Open(_), true) | (_, false) => return Err(ErrorKind::InvalidData.into()),
                (command, true) => self.apply(command),
            }
            serde_json::to_writer(&mut *output, &self.state)?;
            output.write_all(b"\n")?;
            output.flush()?;
        }
        Ok(())
    }

    /// One scan shows the first page. A project whose first page failed is
    /// never browsed: every later command is denied.
    fn open(&mut self, root: &str) {
        match Project::open(root) {
            Ok(project) => self.project = Some(project),
            Err(fault) => return self.fault(fault, CHANGED),
        }
        self.directory_page(String::new(), None, 1);
        if self.state.error.is_some() {
            self.project = None;
        }
    }

    fn apply(&mut self, command: Command) {
        self.state.error = None;
        match command {
            Command::Open(_) => unreachable!("run opens the project"),
            Command::List(dir) => self.list(dir),
            Command::More => self.more(),
            Command::Preview(path) => self.read_view(ViewRead::Preview(path)),
            Command::Next => self.turn(true),
            Command::Prev => self.turn(false),
            Command::Pin(path) => self.pin(path),
            Command::Compare => self.compare(),
            Command::Release => self.release(),
        }
    }

    fn call(
        &mut self,
        op: impl FnOnce(&mut Project, u64) -> Result<Reply, Fault>,
    ) -> Result<Reply, Fault> {
        let id = self.next;
        self.next += 1;
        op(self.project.as_mut().ok_or(Fault::Denied)?, id)
    }

    /// A reply this request never asks for, or a page of another file.
    /// Nothing from a broken view stays on screen or remains readable.
    fn protocol(&mut self) {
        self.project = None;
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
        // Starting a stream ends the previous one, even on failure.
        self.state.next = None;
        self.directory_page(dir, None, 1);
    }

    /// Replaces the visible page; the project keeps no earlier one either.
    fn more(&mut self) {
        let Some(cursor) = self.state.next.take() else {
            self.state.error = Some(NO_MORE);
            return;
        };
        self.directory_page(
            self.state.dir.clone(),
            Some(cursor),
            self.state.page.saturating_add(1),
        );
    }

    fn directory_page(&mut self, dir: String, cursor: Option<u64>, page: u32) {
        match self.call(|project, id| project.browse_page(dir, cursor, id)) {
            Ok(Reply::DirectoryPage {
                dir,
                entries,
                next,
                skipped,
                ..
            }) => self.show(dir, entries, next, skipped, page),
            Ok(_) => self.protocol(),
            Err(fault) => self.fault(fault, CHANGED),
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
        self.read_view(ViewRead::Turn { cursor, forward });
    }

    fn read_view(&mut self, read: ViewRead) {
        let turn = matches!(read, ViewRead::Turn { .. });
        let diff = matches!(read, ViewRead::Compare(_));
        let result = self.call(|project, id| match read {
            ViewRead::Preview(path) => project.preview(&path, id),
            ViewRead::Turn { cursor, forward } => project.turn(cursor, forward, id),
            ViewRead::Compare(baseline) => project.compare_file(baseline, id),
        });
        match result {
            Ok(Reply::Preview {
                path,
                text,
                offset,
                total,
                cursor,
            }) => {
                // Only this view knows the file selected by a cursor or pin.
                let wrong_path = if turn {
                    self.state.view.as_ref().is_none_or(|v| v.path != path)
                } else if diff {
                    self.state.pin.as_ref().is_none_or(|pin| pin.path != path)
                } else {
                    false
                };
                if wrong_path {
                    self.protocol();
                    return;
                }
                self.state.view = Some(View {
                    path,
                    text,
                    diff,
                    offset: if diff { 0 } else { offset },
                    total,
                    cursor,
                });
            }
            Ok(_) => self.protocol(),
            Err(fault) => {
                // Other turn faults keep the shown page and its cursor.
                if !turn || fault == Fault::Changed {
                    self.state.view = None;
                }
                self.fault(fault, if diff { PIN_CHANGED } else { CHANGED });
            }
        }
    }

    fn pin(&mut self, path: String) {
        if self.state.pin.is_some() {
            self.state.error = Some(PINNED);
            return;
        }
        match self.call(|project, id| project.baseline_file(path, id)) {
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
        self.read_view(ViewRead::Compare(baseline));
    }

    fn release(&mut self) {
        let Some(baseline) = self.state.pin.as_ref().map(|pin| pin.baseline) else {
            self.state.error = Some(NO_PIN);
            return;
        };
        match self.call(|project, _| project.release_file(baseline)) {
            // `Changed`: the project holds no such baseline, so nothing is pinned.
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
