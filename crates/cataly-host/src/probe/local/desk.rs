//! One private desktop connection owns all grants. Workers never wait on the
//! renderer: only a version hint crosses the side channel; reads pull pages.
//! macOS serves only plain chats and read-only selected reviews. Edits,
//! drafts, checks, saved history, delegation and standby are Linux-only.
#[cfg(target_os = "linux")]
mod action;
#[cfg(target_os = "linux")]
mod apply;
mod chat;
#[cfg(target_os = "linux")]
mod checks;
#[cfg(target_os = "linux")]
mod context;
mod control;
#[cfg(target_os = "linux")]
mod native;
mod pressure;
use super::dialogue::Input;
use super::journal;
use super::policy::Policy;
use super::{Failure, Grant, Project, Target, fault};
#[cfg(target_os = "linux")]
use super::{check, history::Continuation};
use crate::ipc::windows::{Windows, query_text};
#[cfg(target_os = "linux")]
use crate::probe::review;
use crate::probe::{
    memory,
    receipt::storage,
    session_id,
    sessions::{self, changes::Changes},
};
#[cfg(target_os = "linux")]
use crate::project::review::edit::Proposal;
use cataly_core::budget::{Budget, Charge, Lease};
use cataly_core::turn::{Phase, Turn, accepts_offer};
use cataly_core::{Outcome, Storage};
use cataly_protocol::{self as wire, Fault, Reply, Request, TurnInfo, TurnPhase};
use std::{
    fs::File,
    io,
    os::{fd::OwnedFd, unix::net::UnixStream},
    path::Path,
    sync::atomic::AtomicBool,
    sync::{Arc, Mutex, MutexGuard},
    time::Instant,
};
use tokio::sync::Notify;

// Diff generation needs temporary work space. Once staged only the turn,
// before/after text, escaped diff, preview and file pins remain live.
#[cfg(target_os = "linux")]
const EDIT_WORK: u64 = 8 << 20;
#[cfg(target_os = "linux")]
const EDIT_RETAINED: u64 = 16 * wire::MAX_TEXT as u64;
// Shown with the guard path in every project turn offer.
#[cfg(target_os = "linux")]
const GUARD: &str = "Sandlock";
#[cfg(target_os = "macos")]
const GUARD: &str = "sandbox-exec";

struct State {
    turn: Turn,
    #[cfg(target_os = "linux")]
    draft_staged: bool,
    #[cfg(target_os = "linux")]
    write: Option<Box<native::Pending>>,
    #[cfg(target_os = "linux")]
    write_deadline: Option<Instant>,
    #[cfg(target_os = "linux")]
    proposal: Option<Proposal>,
    #[cfg(target_os = "linux")]
    preflight: apply::Requirement,
    cause: Option<Fault>,
    storage_failed: bool,
    #[cfg(target_os = "linux")]
    history: Option<[u8; 32]>,
    reservation: Lease,
    pressured: bool,
    attempted_body_bytes: Option<u64>,
    tokens: Option<wire::TokenUsage>,
}

impl State {
    fn new(reservation: Lease) -> Self {
        Self {
            turn: Turn::new(wire::MAX_TEXT),
            #[cfg(target_os = "linux")]
            draft_staged: false,
            #[cfg(target_os = "linux")]
            write: None,
            #[cfg(target_os = "linux")]
            write_deadline: None,
            reservation,
            #[cfg(target_os = "linux")]
            proposal: None,
            #[cfg(target_os = "linux")]
            preflight: apply::Requirement::Optional,
            cause: None,
            storage_failed: false,
            #[cfg(target_os = "linux")]
            history: None,
            pressured: false,
            attempted_body_bytes: None,
            tokens: None,
        }
    }
}

pub(super) struct Job {
    #[cfg(target_os = "linux")]
    pub(super) delegated: bool,
    // Zero means no native tool rights. Positive counts bind a fixed set
    // of scratch slots, not a budget for arbitrary write calls.
    #[cfg(target_os = "linux")]
    pub(super) draft: u32,
    session: String,
    root: String,
    // Edits, drafts, checks and delegation bind to the project they came from.
    #[cfg(target_os = "linux")]
    project_generation: u64,
    window: u64,
    pub(super) policy: Arc<Policy>,
    state: Mutex<State>,
    // Only a Linux archive drain waits for a responding turn to finish.
    #[cfg(target_os = "linux")]
    terminal: std::sync::Condvar,
    changes: Arc<Changes>,
    pub(super) cancel: Notify,
}

impl Job {
    // A panic cannot manufacture a successful result or leave the UI waiting
    // forever. A pending receipt remains a fence against later execution.
    fn owner_lost(&self) {
        let mut state = self.lock();
        if state.turn.finish(None) {
            #[cfg(target_os = "linux")]
            {
                state.write = None;
            }
            state.cause = Some(Fault::Unavailable);
            state.storage_failed = true;
            state.reservation.resize(wire::MAX_TEXT as u64);
            drop(state);
            #[cfg(target_os = "linux")]
            self.terminal.notify_all();
            self.changes.changed();
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub(super) fn stopped(&self) -> bool {
        self.lock().turn.phase() == Phase::Stopping
    }

    pub(super) fn begin(&self) -> Result<(), Failure> {
        if !self.lock().turn.begin() {
            return Err(Failure::Denied);
        }
        self.changes.changed();
        Ok(())
    }

    pub(super) fn append(&self, text: &str) -> Result<(), Failure> {
        let mut state = self.lock();
        let len = state.turn.text().len();
        // Bound the blind spot on hosts with no usable cgroup notifications.
        // Never read procfs per token or while holding a control lock.
        if len / wire::TURN_PAGE != (len + text.len()) / wire::TURN_PAGE {
            drop(state);
            if memory::available().is_ok_and(|n| n < cataly_core::pressure::HEADROOM) {
                self.request_stop(true);
                return Err(Failure::Cancellation);
            }
            state = self.lock();
        }
        if state.turn.phase() == Phase::Stopping {
            return Err(Failure::Cancellation);
        }
        if !state.turn.append(text) {
            if text.len() > wire::MAX_TEXT - len {
                state.turn.mark_missing();
                return Err(Failure::Oversize);
            }
            return Err(Failure::Protocol);
        }
        drop(state);
        self.changes.changed();
        Ok(())
    }

    // The relay releases the charge as soon as the backing buffer goes away.
    // An exhausted reservation ends this response, not every job on the host.
    pub(super) fn reserve_event(
        &self,
        charge: &mut Option<Charge>,
        bytes: u64,
    ) -> Result<(), Failure> {
        if let Some(extra) = charge {
            if extra.resize(bytes) {
                return Ok(());
            }
        } else if let Some(extra) = self.lock().reservation.reserve_extra(bytes) {
            *charge = Some(extra);
            return Ok(());
        }
        let mut state = self.lock();
        state.turn.mark_missing();
        state.pressured = true;
        Err(Failure::Oversize)
    }

    fn stop(&self) {
        self.request_stop(false);
    }

    // Closing a window stops turns not yet sent and, on Linux, any draft:
    // its write approvals can only be decided in that window.
    fn bound_to_window(&self) -> bool {
        #[cfg(target_os = "linux")]
        if self.draft != 0 {
            return true;
        }
        !self.lock().turn.started()
    }

    pub(super) fn request_stop(&self, pressure: bool) {
        let mut state = self.lock();
        if state.turn.stop() {
            #[cfg(target_os = "linux")]
            {
                state.write = None;
            }
            state.pressured = pressure;
            drop(state);
            self.cancel.notify_one();
            self.changes.changed();
        }
    }

    pub(super) fn attempt(&self, bytes: usize) -> Result<(), Failure> {
        if !cataly_core::pressure::allows(memory::available().ok(), 0, false) {
            self.request_stop(true);
            return Err(Failure::Denied);
        }
        let mut state = self.lock();
        if state.attempted_body_bytes.is_some() || state.turn.phase() != Phase::Sending {
            return Err(Failure::Denied);
        }
        state.attempted_body_bytes = Some(bytes as u64);
        Ok(())
    }

    pub(super) fn report(&self, tokens: wire::TokenUsage) {
        self.lock().tokens = Some(tokens);
    }

    fn usage(&self, version: u64) -> Result<Reply, Fault> {
        let state = self.lock();
        if state.turn.version() != version {
            return Err(Fault::Changed);
        }
        if state.turn.phase() != Phase::Finished {
            return Err(Fault::Busy);
        }
        Ok(Reply::TurnUsage {
            session: self.session.clone(),
            version,
            attempted_body_bytes: state.attempted_body_bytes,
            tokens: state
                .tokens
                .filter(|_| state.turn.success() && state.attempted_body_bytes.is_some()),
        })
    }

    fn info(&self) -> TurnInfo {
        let state = self.lock();
        #[cfg(target_os = "linux")]
        let (waiting, archived) = (state.write.is_some(), state.history.is_some());
        #[cfg(target_os = "macos")]
        let (waiting, archived) = (false, false);
        let storage = if state.storage_failed {
            Storage::Failed
        } else if archived && state.turn.phase() == Phase::Finished {
            Storage::Saved
        } else {
            Storage::Unconfirmed
        };
        let evidence = state.turn.snapshot(waiting, storage);
        let success = evidence.outcome == Outcome::Succeeded;
        let storage_failed = evidence.storage == Storage::Failed;
        TurnInfo {
            #[cfg(target_os = "linux")]
            editable: state.proposal.is_some() && !storage_failed && success,
            #[cfg(target_os = "macos")]
            editable: false,
            session: self.session.clone(),
            root: self.root.clone(),
            version: state.turn.version(),
            started: state.turn.started(),
            bytes: state.turn.text().len() as u64,
            success,
            phase: match state.turn.phase() {
                Phase::Starting => TurnPhase::Starting,
                Phase::Sending => TurnPhase::Sending,
                Phase::Responding => TurnPhase::Responding,
                Phase::Stopping => TurnPhase::Stopping,
                Phase::Finished => TurnPhase::Finished,
            },
            cause: state.cause,
            storage_failed,
        }
    }

    #[cfg(target_os = "linux")]
    pub(super) fn retained(&self, result: io::Result<[u8; 32]>) {
        let mut state = self.lock();
        match result {
            Ok(digest) => state.history = Some(digest),
            Err(_) => state.storage_failed = true,
        }
    }

    #[cfg(target_os = "macos")]
    fn complete(
        &self,
        result: Result<String, Failure>,
        receipt: storage::Pending,
        source: Project,
    ) {
        // Release the pinned review before the receipt is synced.
        drop(source);
        self.finish(result, receipt);
    }

    #[cfg(target_os = "linux")]
    fn complete(
        &self,
        result: Result<String, Failure>,
        receipt: storage::Pending,
        source: Project,
    ) {
        let mut proposal = None;
        let result = if source.editing() {
            result.and_then(|text| {
                proposal = Some(source.stage(&text).map_err(|e| {
                    if e == Fault::TooLarge {
                        Failure::Oversize
                    } else {
                        Failure::Protocol
                    }
                })?);
                Ok(text)
            })
        } else {
            result
        };
        self.finish(result, receipt, proposal);
    }

    pub(super) fn chat_complete(&self, result: Result<String, Failure>, receipt: storage::Pending) {
        self.finish(
            result,
            receipt,
            #[cfg(target_os = "linux")]
            None,
        );
    }

    fn finish(
        &self,
        result: Result<String, Failure>,
        receipt: storage::Pending,
        #[cfg(target_os = "linux")] proposal: Option<Proposal>,
    ) {
        let (started, history, pressured, archive_failed, missing_from) = {
            let state = self.lock();
            // Nothing on macOS retains an OMP archive.
            #[cfg(target_os = "linux")]
            let history = state.history;
            #[cfg(target_os = "macos")]
            let history = None;
            (
                state.turn.started(),
                history,
                state.pressured,
                state.storage_failed,
                state.turn.missing_from(),
            )
        };
        let (text, cause) = match result {
            Ok(text) => (Some(text), None),
            Err(Failure::Cancellation | Failure::Denied | Failure::Oversize) if pressured => {
                (None, Some(Fault::MemoryPressure))
            }
            Err(e) => (None, Some(fault(e))),
        };
        let storage_failed = journal::finish(
            receipt,
            &self.session,
            started,
            cause,
            history,
            archive_failed,
            missing_from,
        )
        .is_err()
            || cause == Some(Fault::Storage);
        let mut state = self.lock();
        state.cause = cause;
        #[cfg(target_os = "linux")]
        {
            state.reservation.resize(if proposal.is_some() {
                EDIT_RETAINED
            } else {
                wire::MAX_TEXT as u64
            });
            state.proposal = proposal;
            state.write = None;
        }
        #[cfg(target_os = "macos")]
        state.reservation.resize(wire::MAX_TEXT as u64);
        state.storage_failed |= storage_failed;
        if !state.turn.finish(text) {
            state.cause = Some(Fault::Protocol);
            state.turn.finish(None);
        }
        drop(state);
        #[cfg(target_os = "linux")]
        self.terminal.notify_all();
        self.changes.changed();
    }
}

struct Bundle {
    revision: u64,
    digest: [u8; 32],
    text: String,
}
struct Offer {
    session: String,
    phrase: String,
    expires: Instant,
    policy: Arc<Policy>,
    prompt: Option<chat::Prompt>,
}
// The synchronous IPC owner creates this, with its pressure watcher, only for
// approved work and drops both once every owner is joined. Never abort a
// task: it owns the lifeline until child teardown is complete.
struct Scheduler {
    // Dropped first. It holds only weak links to work.
    monitor: pressure::Monitor,
    runtime: tokio::runtime::Runtime,
}

impl Scheduler {
    fn start() -> Result<Self, Fault> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("turn-io")
            .max_blocking_threads(8)
            .thread_keep_alive(std::time::Duration::from_secs(1))
            .enable_io()
            .enable_time()
            .build()
            .map_err(|_| Fault::Unavailable)?;
        // Watch before any job or check is handed to a worker.
        Ok(Self {
            monitor: pressure::Monitor::start(),
            runtime,
        })
    }

    fn spawn<F>(&self, work: F) -> Task<F::Output>
    where
        F: Future + Send + 'static,
        F::Output: Send + 'static,
    {
        Task(self.runtime.handle().clone(), self.runtime.spawn(work))
    }

    // A completed task leaves this count only after its join is woken, so a
    // just-joined owner can defer release to a later event, never hasten it.
    fn idle(&self) -> bool {
        self.runtime.metrics().num_alive_tasks() == 0
    }
}

// Absent before approved work and again once it is all joined. A failed start
// stays: no later approval retries it.
type Engine = Option<Result<Scheduler, Fault>>;

fn runtime<'a>(
    engine: &'a mut Engine,
    observer: &pressure::Observer,
) -> Result<&'a Scheduler, Fault> {
    engine
        .get_or_insert_with(|| {
            let scheduler = Scheduler::start()?;
            observer.attach(&scheduler.monitor);
            Ok(scheduler)
        })
        .as_ref()
        .map_err(|e| *e)
}

// Every task handle lives in a turn slot, a chat owner or the check run, and
// leaves it only through a join. Empty containers and a runtime with no live
// task prove no owner is left. Any cleanup, owner or journal failure keeps
// the scheduler and watcher. Called on host events only, holding no lock.
fn retire(
    engine: &mut Engine,
    slots: &[Slot],
    chats: &chat::Chats,
    #[cfg(target_os = "linux")] checks: &checks::Checks,
    failed: bool,
) {
    let free = !failed && slots.is_empty() && chats.len() == 0 && chats.healthy();
    #[cfg(target_os = "linux")]
    let free = free && checks.occupied() == 0 && checks.ready().is_ok();
    if free && matches!(&*engine, Some(Ok(scheduler)) if scheduler.idle()) {
        // Stops the watch, then joins the idle runtime's threads.
        *engine = None;
    }
}

struct Task<T>(tokio::runtime::Handle, tokio::task::JoinHandle<T>);

impl<T> Task<T> {
    fn is_finished(&self) -> bool {
        self.1.is_finished()
    }

    fn join(self) -> Result<T, tokio::task::JoinError> {
        self.0.block_on(self.1)
    }
}

struct Slot {
    job: Arc<Job>,
    owner: Option<Task<()>>,
}

fn starting(slots: &[Slot]) -> usize {
    slots
        .iter()
        .filter(|s| {
            let state = s.job.lock();
            !state.turn.started() && state.turn.phase() != Phase::Finished
        })
        .count()
}

// Admitted work that may still need launch memory, including a Linux check.
fn launching(slots: &[Slot], #[cfg(target_os = "linux")] checks: &checks::Checks) -> usize {
    let count = starting(slots);
    #[cfg(target_os = "linux")]
    let count = count + checks.starting();
    count
}

// Every capacity slot held by a turn or, on Linux, the project check.
fn occupied(slots: &[Slot], #[cfg(target_os = "linux")] checks: &checks::Checks) -> usize {
    let count = slots.len();
    #[cfg(target_os = "linux")]
    let count = count + checks.occupied();
    count
}

// Metadata only: pins never keep a job, its grant, or a second text buffer alive.
struct Selection {
    id: u64,
    session: String,
    version: u64,
    bytes: usize,
    partial_copy: bool,
}

#[derive(Default)]
struct View {
    project: Option<Project>,
    selection: Option<Selection>,
    preview: Option<Bundle>,
    offer: Option<Offer>,
    #[cfg(target_os = "linux")]
    applying: Option<apply::Decision>,
    #[cfg(target_os = "linux")]
    check: Option<action::PendingCheck>,
    #[cfg(target_os = "linux")]
    context: Option<action::Prepared>,
    #[cfg(target_os = "linux")]
    resume: Option<Box<native::Resume>>,
    #[cfg(target_os = "linux")]
    generation: u64,
}

// macOS Local serves plain chats and read-only selected reviews only. Every
// other request, including one nested in a window, fails before it can
// consume or reset an offer, a pin or a grant.
#[cfg(target_os = "macos")]
fn supported(request: &Request) -> bool {
    match request {
        Request::InWindow { request, .. } => supported(request),
        Request::OpenWindow
        | Request::CloseWindow { .. }
        | Request::Open { .. }
        | Request::List { .. }
        | Request::DirectoryPage { .. }
        | Request::CloseDirectory { .. }
        | Request::Preview { .. }
        | Request::Page { .. }
        | Request::SeekPage { .. }
        | Request::Baseline { .. }
        | Request::Compare { .. }
        | Request::ReadReview { .. }
        | Request::PrepareReview { .. }
        | Request::VerifyReview { .. }
        | Request::ReleaseReview { .. }
        | Request::RecoverReview { .. }
        | Request::OfferTurn { .. }
        | Request::DecideTurn { .. }
        | Request::OfferChat { .. }
        | Request::EndChat { .. }
        | Request::WatchTurns
        | Request::ReadTurn { .. }
        | Request::PinTurn { .. }
        | Request::Text { .. }
        | Request::StopTurn { .. }
        | Request::ForgetTurn { .. }
        | Request::TurnUsage { .. }
        | Request::Revoke
        | Request::Recovery
        | Request::PendingRecords
        | Request::ProviderStatus
        | Request::Memory
        | Request::Resources
        | Request::SetCapacity { .. } => true,
        _ => false,
    }
}

pub(crate) fn serve(
    target: Target,
    records: &Path,
    channel: &UnixStream,
    hints: UnixStream,
    #[cfg(target_os = "linux")] standby: Option<UnixStream>,
) -> io::Result<()> {
    let target = Arc::new(target);
    let changes = Arc::new(Changes::new(Some(hints)));
    let mut engine: Engine = None;
    let mut slots: Vec<Slot> = Vec::new();
    let role = if target.archive.is_some() {
        wire::HostRole::LocalHistory
    } else {
        wire::HostRole::Local
    };
    let observer = pressure::Observer::default();
    let mut chats = chat::Chats::default();
    #[cfg(target_os = "linux")]
    let mut checks = checks::Checks::default();
    let mut capacity = wire::TURN_LIMIT;
    // Host-side turn payloads and working space, separate from OMP's RSS
    // admission and the untouched control allowance. No allocation on reserve.
    // Each dialogue may still own its previous (forgotten) answer while
    // accepting the next one. Charge both until the owner drops the old Arc.
    const TOTAL: u64 = 160 << 20;
    const CONTROL: u64 = 8 << 20;
    let budget = Budget::new(
        2 * wire::MAX_JOBS,
        TOTAL,
        CONTROL,
        wire::MAX_TEXT as u64,
        16 << 20,
    )
    .unwrap();
    let mut views = Windows::<View>::with_budget(role, budget.clone());
    let writer = journal::Writer::acquire(records);
    let startup = writer
        .as_ref()
        .map_err(|e| *e)
        .and_then(journal::Writer::startup);
    let mut journal_failed = false;
    // A forgotten turn whose owner failed to join leaves no slot to fence.
    let mut owner_failed = false;
    let unresolved = startup.as_deref().map(journal::unresolved).map_err(|e| *e);
    let mut revoked = false;
    #[cfg(target_os = "linux")]
    let detached = std::cell::Cell::new(false);
    let mut dispatch =
        |request,
         id,
         #[cfg(target_os = "linux")] restored: bool,
         #[cfg(target_os = "linux")] checks: &mut checks::Checks| {
            changes.received();
            #[cfg(target_os = "macos")]
            if !supported(&request) {
                return Err(Fault::Unsupported);
            }
            #[cfg(target_os = "linux")]
            if detached.get() {
                return Err(Fault::Denied);
            }
            #[cfg(target_os = "linux")]
            if restored
                && !matches!(
                    request,
                    Request::WatchTurns
                        | Request::ReadTurn { .. }
                        | Request::StopTurn { .. }
                        | Request::ResumeTurns
                )
            {
                return Err(Fault::Denied);
            }
            chats.reap();
            #[cfg(target_os = "linux")]
            checks.reap();
            retire(
                &mut engine,
                &slots,
                &chats,
                #[cfg(target_os = "linux")]
                checks,
                journal_failed || owner_failed,
            );
            // Expire file pins and policy watchers on the next host event; no
            // idle timer. A revoked grant cannot keep a payload reservation.
            let now = Instant::now();
            for view in views.views_mut() {
                if matches!(request, Request::Revoke) {
                    #[cfg(target_os = "linux")]
                    {
                        view.applying = None;
                    }
                    view.selection = None;
                    view.offer = None;
                    #[cfg(target_os = "linux")]
                    {
                        view.check = None;
                        view.context = None;
                        view.resume = None;
                    }
                    view.preview = None;
                } else {
                    #[cfg(target_os = "linux")]
                    if view
                        .applying
                        .as_ref()
                        .is_some_and(|decision| decision.expired(now))
                    {
                        view.applying = None;
                    }
                    #[cfg(target_os = "linux")]
                    if view
                        .check
                        .as_ref()
                        .is_some_and(|pending| pending.offer.expired(now))
                    {
                        view.check = None;
                    }
                    if view
                        .offer
                        .as_ref()
                        .is_some_and(|offer| now >= offer.expires)
                    {
                        view.offer = None;
                    }
                }
            }
            match &request {
                Request::CloseWindow { window } => {
                    chats.stop(Some(*window));
                    #[cfg(target_os = "linux")]
                    checks.close(*window);
                    for slot in &slots {
                        if slot.job.window == *window && slot.job.bound_to_window() {
                            slot.job.stop();
                        }
                    }
                }
                #[cfg(target_os = "linux")]
                Request::ResumeTurns if restored && id == 1 => {
                    views = Windows::with_budget(role, budget.clone());
                    chats.stop(None);
                }
                Request::Revoke => {
                    revoked = true;
                    #[cfg(target_os = "linux")]
                    checks.stop();
                    chats.stop(None);
                    for slot in &slots {
                        slot.job.stop();
                    }
                    return Ok(Reply::Revoked);
                }
                Request::Recovery => return startup.clone().map(Reply::Recovery),
                Request::PendingRecords => {
                    return unresolved
                        .as_ref()
                        .map(|ids| Reply::PendingRecords {
                            sessions: ids.iter().copied().map(str::to_owned).collect(),
                        })
                        .map_err(|e| *e);
                }
                Request::ProviderStatus => {
                    return Ok(Reply::ProviderStatus {
                        port: target.endpoint.port,
                        model: target.endpoint.model.clone(),
                        hold: target.endpoint.hold.get().or_else(|| {
                            (!matches!(&unresolved, Ok(ids) if ids.is_empty()))
                                .then_some(wire::ProviderHold::Unresolved)
                        }),
                    });
                }
                Request::Memory => {
                    // A live estimate; only a running event watch counts.
                    let watching = matches!(&engine, Some(Ok(s)) if s.monitor.watching());
                    let snapshot = memory::snapshot(
                        launching(
                            &slots,
                            #[cfg(target_os = "linux")]
                            checks,
                        ),
                        watching,
                    );
                    if matches!(
                        snapshot,
                        Reply::Memory {
                            level: wire::MemoryLevel::Reclaim
                                | wire::MemoryLevel::Limited
                                | wire::MemoryLevel::Critical,
                            ..
                        }
                    ) {
                        observer.reclaim();
                    }
                    return Ok(snapshot);
                }
                Request::Resources => {
                    return Ok(Reply::Resources {
                        jobs: capacity as u32,
                        occupied: occupied(
                            &slots,
                            #[cfg(target_os = "linux")]
                            checks,
                        ) as u32,
                        conversations: chats.len() as u32,
                        reserved: budget.used(),
                        body_limit: TOTAL - CONTROL,
                        control: CONTROL,
                        revoked,
                    });
                }
                Request::SetCapacity { jobs } => {
                    capacity = crate::ipc::capacity(
                        *jobs,
                        occupied(
                            &slots,
                            #[cfg(target_os = "linux")]
                            checks,
                        ) != 0
                            || chats.len() != 0,
                    )?;
                    return Ok(Reply::Capacity { jobs: *jobs });
                }
                _ => {}
            }
            let inner = match &request {
                Request::InWindow { request, .. } => request.as_ref(),
                request => request,
            };
            if matches!(
                inner,
                Request::OpenTranscript { .. }
                    | Request::OpenExcerpts { .. }
                    | Request::OpenBranchExcerpts { .. }
                    | Request::ListBranches { .. }
                    | Request::OpenBranch { .. }
                    | Request::StageDraft { .. }
                    | Request::StageDraftSet { .. }
                    | Request::PrepareEdit { .. }
                    | Request::PrepareReview { .. }
                    | Request::Baseline { .. }
                    | Request::Compare { .. }
            ) {
                sessions::reserve(
                    launching(
                        &slots,
                        #[cfg(target_os = "linux")]
                        checks,
                    ),
                    false,
                    memory::available,
                )?;
            }
            #[cfg(target_os = "linux")]
            let last = views.len() == 1;
            let reply = views.dispatch(request, id, |view, window, request| {
                // Take before any fallible admission check: a rejected decision
                // is not a reusable grant, even when capacity changes later.
                let pending_turn = if matches!(request, Request::DecideTurn { .. }) {
                    view.offer.take()
                } else {
                    None
                };
                #[cfg(target_os = "linux")]
                let pending_apply = if matches!(request, Request::DecideApply { .. }) {
                    view.applying.take()
                } else {
                    None
                };
                #[cfg(target_os = "linux")]
                let pending_check = if matches!(request, Request::DecideCheck { .. }) {
                    view.check.take()
                } else {
                    None
                };
                let model_offer = matches!(
                    request,
                    Request::OfferContext { .. }
                        | Request::OfferResume { .. }
                        | Request::OfferChat { .. }
                        | Request::OfferSavedChat { .. }
                        | Request::OfferDraft { .. }
                        | Request::OfferDraftSet { .. }
                        | Request::OfferTurn { .. }
                );
                let preparing = matches!(
                    request,
                    Request::PrepareContext { .. }
                        | Request::PrepareResume { .. }
                        | Request::StageDraft { .. }
                        | Request::StageDraftSet { .. }
                );
                let checking = matches!(
                    request,
                    Request::OfferCheck { .. }
                        | Request::OfferSuggestedCheck { .. }
                        | Request::OfferEditCheck { .. }
                );
                let changing = matches!(
                    request,
                    Request::Open { .. }
                        | Request::PrepareEdit { .. }
                        | Request::PrepareReview { .. }
                        | Request::Baseline { .. }
                        | Request::Compare { .. }
                );
                if model_offer
                    || preparing
                    || checking
                    || changing
                    || matches!(request, Request::OfferApply { .. })
                {
                    #[cfg(target_os = "linux")]
                    {
                        view.check = None;
                    }
                    view.offer = None;
                    #[cfg(target_os = "linux")]
                    {
                        view.applying = None;
                        if !matches!(request, Request::OfferContext { .. }) {
                            view.context = None;
                        }
                        if !matches!(request, Request::OfferResume { .. }) {
                            view.resume = None;
                        }
                    }
                    if preparing {
                        view.preview = None;
                    }
                }
                let model_decision = matches!(
                    request,
                    Request::DecideTurn { .. }
                        | Request::DecideDraft { .. }
                        | Request::DecideDraftPart { .. }
                );
                if (model_offer || model_decision) && target.endpoint.hold.get().is_some() {
                    return Err(Fault::Denied);
                }
                let deciding = model_decision
                    || matches!(
                        request,
                        Request::DecideCheck { .. } | Request::DecideApply { .. }
                    );
                if model_offer
                    || preparing
                    || checking
                    || deciding
                    || matches!(request, Request::OfferApply { .. })
                {
                    if revoked {
                        return Err(Fault::Denied);
                    }
                    if !chats.healthy() {
                        return Err(Fault::Cleanup);
                    }
                    if deciding {
                        #[cfg(target_os = "linux")]
                        checks.ready()?;
                        if journal_failed {
                            return Err(Fault::Storage);
                        }
                        if let Err(fault) = writer
                            .as_ref()
                            .map_err(|e| *e)
                            .and_then(journal::Writer::verify)
                        {
                            journal_failed = true;
                            return Err(fault);
                        }
                        if let Err(fault) = &unresolved {
                            return Err(*fault);
                        }
                        if matches!(&unresolved,Ok(ids) if !ids.is_empty()) {
                            return Err(Fault::Busy);
                        }
                        for slot in &slots {
                            let state = slot.job.lock();
                            if state.storage_failed {
                                return Err(Fault::Storage);
                            }
                            if state.cause == Some(Fault::Cleanup) {
                                return Err(Fault::Cleanup);
                            }
                        }
                    }
                }
                #[cfg(target_os = "linux")]
                if !matches!(
                    request,
                    Request::DecideApply { .. }
                        | Request::WatchTurns
                        | Request::DraftStatus { .. }
                        | Request::TurnUsage { .. }
                        | Request::PinTurn { .. }
                        | Request::WatchCheck { .. }
                        | Request::ReadCheck { .. }
                        | Request::ReadTurn { .. }
                        | Request::Text { .. }
                ) {
                    view.applying = None;
                }
                let find = |session: &str| {
                    slots
                        .iter()
                        .find(|s| s.job.session == session)
                        .map(|s| &s.job)
                        .ok_or(Fault::UnknownSession)
                };
                let live_workers = || {
                    let count = chats.len()
                        + slots
                            .iter()
                            .filter(|s| s.owner.as_ref().is_some_and(|o| !o.is_finished()))
                            .count();
                    #[cfg(target_os = "linux")]
                    let count = count + checks.active();
                    count
                };
                match request {
                    #[cfg(target_os = "linux")]
                    request @ (Request::OfferCheck { .. }
                    | Request::OfferSuggestedCheck { .. }
                    | Request::OfferEditCheck { .. }) => {
                        if let Request::OfferEditCheck { session, .. } = &request {
                            // Opt in before any fallible admission, tool lookup or
                            // snapshot. An unsuccessful offer never permits fallback.
                            let job = find(session)?;
                            if job.window != window || job.project_generation != view.generation {
                                return Err(Fault::Denied);
                            }
                            let mut state = job.lock();
                            if state.proposal.is_none() {
                                return Err(Fault::Denied);
                            }
                            state.preflight = apply::Requirement::Required;
                        }
                        if checks.occupied() != 0 {
                            return Err(Fault::Busy);
                        }
                        sessions::reserve(starting(&slots), false, memory::available)?;
                        let mut lease = budget.enter().ok_or(Fault::Capacity)?;
                        if !lease.resize(1 << 20) {
                            return Err(Fault::MemoryPressure);
                        }
                        let (pending, reply) = action::PendingCheck::prepare(
                            request, view, window, records, lease, find,
                        )?;
                        view.check = Some(pending);
                        Ok(reply)
                    }
                    #[cfg(target_os = "linux")]
                    Request::DecideCheck {
                        session,
                        input,
                        sha256,
                    } => {
                        let action::PendingCheck {
                            offer,
                            lease,
                            parent,
                        } = pending_check.ok_or(Fault::Denied)?;
                        if let Some((parent, version)) = parent {
                            drop(find(&parent)?.confirmed_source(
                                version,
                                window,
                                view.generation,
                            )?);
                        }
                        if checks.occupied() != 0 {
                            return Err(Fault::Busy);
                        }
                        if slots.len() >= capacity || live_workers() >= capacity {
                            return Err(Fault::Capacity);
                        }
                        let project = view.project.as_ref().ok_or(Fault::Denied)?;
                        let (approved, scheduler) = offer
                            .approve(
                                project,
                                (&session, &input, sha256),
                                writer.as_ref().map_err(|e| *e)?,
                                channel,
                                || {
                                    sessions::reserve(starting(&slots), true, memory::available)?;
                                    runtime(&mut engine, &observer)
                                },
                            )
                            .inspect_err(|fault| {
                                if *fault == Fault::Storage {
                                    journal_failed = true;
                                }
                            })?;
                        checks.launch(
                            (window, view.generation, session),
                            approved,
                            lease,
                            &changes,
                            scheduler,
                        )
                    }
                    #[cfg(target_os = "linux")]
                    Request::WatchCheck { .. }
                    | Request::ReadCheck { .. }
                    | Request::StopCheck { .. }
                    | Request::ForgetCheck { .. } => {
                        checks.dispatch(request, window, view.generation, id, &changes)
                    }
                    #[cfg(target_os = "linux")]
                    Request::Open { .. } if checks.owns(window) => Err(Fault::Busy),
                    #[cfg(target_os = "linux")]
                    Request::ResumeTurns if restored && id == 1 => {
                        // The new connection has a fresh read-only view, no grants.
                        for slot in &slots {
                            let mut state = slot.job.lock();
                            state.turn.disconnect();
                            if !state.turn.started() {
                                drop(state);
                                slot.job.stop();
                            }
                        }
                        changes.arm()?;
                        changes.changed();
                        Ok(Reply::Turns(slots.iter().map(|s| s.job.info()).collect()))
                    }
                    #[cfg(target_os = "linux")]
                    Request::DetachTurns { sessions } => {
                        if !last
                            || revoked
                            || target.archive.is_none()
                            || view.offer.is_some()
                            || view.applying.is_some()
                            || view.check.is_some()
                            || checks.occupied() != 0
                            || sessions.is_empty()
                            || sessions.len() > slots.len()
                        {
                            return Err(Fault::Denied);
                        }
                        // The immutable, single-turn session ids are the grant scope.
                        // Only keep an already responding POST, never initiate one.
                        for (index, session) in sessions.iter().enumerate() {
                            if sessions[..index].contains(session)
                                || !find(session)?.lock().turn.can_drain()
                            {
                                return Err(Fault::Changed);
                            }
                        }
                        if slots.iter().any(|s| {
                            !sessions.contains(&s.job.session)
                                && s.job.lock().turn.phase() != Phase::Finished
                        }) {
                            return Err(Fault::Busy);
                        }
                        detached.set(true);
                        observer.detach();
                        Ok(Reply::Detached)
                    }
                    Request::WatchTurns => {
                        changes.arm()?;
                        Ok(Reply::Turns(slots.iter().map(|s| s.job.info()).collect()))
                    }
                    Request::TurnUsage { session, version } => find(&session)?.usage(version),
                    Request::StopTurn { session } => {
                        let job = find(&session)?;
                        job.stop();
                        Ok(Reply::Turn(job.info()))
                    }
                    Request::ReadTurn {
                        session,
                        version,
                        offset,
                    } => {
                        let state = find(&session)?.lock();
                        let total = state.turn.text().len() as u64;
                        if offset >= total {
                            return Err(Fault::Changed);
                        }
                        let text = state
                            .turn
                            .read(version, offset as usize, wire::TURN_PAGE)
                            .ok_or(Fault::Changed)?
                            .to_owned();
                        Ok(Reply::Preview {
                            path: session,
                            offset,
                            total,
                            cursor: version,
                            text,
                        })
                    }
                    Request::PinTurn {
                        session,
                        version,
                        partial_copy,
                    } => {
                        if revoked {
                            return Err(Fault::Denied);
                        }
                        let state = find(&session)?.lock();
                        if state.turn.version() != version {
                            return Err(Fault::Changed);
                        }
                        let bytes = state.turn.text().len();
                        let content = if let Some(from) = state.turn.missing_from() {
                            wire::TurnContent::MissingTail { from }
                        } else if state.turn.success() {
                            wire::TurnContent::Confirmed
                        } else if state.turn.phase() == Phase::Finished {
                            wire::TurnContent::Unconfirmed
                        } else {
                            wire::TurnContent::Draft
                        };
                        view.selection = Some(Selection {
                            id,
                            session: session.clone(),
                            version,
                            bytes,
                            partial_copy,
                        });
                        Ok(Reply::TurnPin {
                            pin: id,
                            session,
                            version,
                            bytes: bytes as u64,
                            content,
                        })
                    }
                    Request::Text { source, query } => {
                        let (state, selection) = match &source {
                            wire::TextSource::Turn { session, version } => {
                                if matches!(
                                    query,
                                    wire::TextQuery::Utf16Range { .. }
                                        | wire::TextQuery::FindPage { .. }
                                ) {
                                    return Err(Fault::Unsupported);
                                }
                                let state = find(session)?.lock();
                                if state.turn.version() != *version {
                                    return Err(Fault::Changed);
                                }
                                (state, None)
                            }
                            wire::TextSource::TurnPin { pin, bytes } => {
                                let selection = view
                                    .selection
                                    .as_ref()
                                    .filter(|s| s.id == *pin && s.bytes as u64 == *bytes)
                                    .ok_or(Fault::Changed)?;
                                (
                                    find(&selection.session).map_err(|_| Fault::Changed)?.lock(),
                                    Some(selection),
                                )
                            }
                            _ => return Err(Fault::Denied),
                        };
                        let (raw, can_copy) = match selection {
                            Some(s) => (
                                state
                                    .turn
                                    .prefix(s.version, s.bytes)
                                    .ok_or(Fault::Changed)?,
                                state.turn.success() || s.partial_copy,
                            ),
                            None => (state.turn.text(), state.turn.success()),
                        };
                        if matches!(query, wire::TextQuery::Copy { .. }) && !can_copy {
                            return Err(Fault::Busy);
                        }
                        let text =
                            cataly_core::text::Document::new(&[raw]).ok_or(Fault::TooLarge)?;
                        query_text(id, &text, query)
                    }
                    Request::EndChat { conversation } => chats.end(window, conversation),
                    #[cfg(target_os = "linux")]
                    Request::DraftStatus { ref session }
                    | Request::DecideDraft { ref session, .. }
                    | Request::DecideDraftPart { ref session, .. } => {
                        let job = find(session)?;
                        if job.draft == 0
                            || job.window != window
                            || job.project_generation != view.generation
                            || revoked
                        {
                            return Err(Fault::Denied);
                        }
                        job.policy.verify()?;
                        match request {
                            Request::DecideDraft {
                                call,
                                sha256,
                                input,
                                ..
                            } => job.decide_draft(&call, sha256, &input, None),
                            Request::DecideDraftPart {
                                call,
                                sha256,
                                input,
                                part,
                                ..
                            } => job.decide_draft(&call, sha256, &input, Some(part)),
                            _ => job.draft_status(),
                        }
                    }
                    #[cfg(target_os = "linux")]
                    Request::OfferDraft { message } => {
                        let (offer, reply) = chats.offer(
                            &target,
                            window,
                            chat::Start::Draft { count: 1, message },
                        )?;
                        view.offer = Some(offer);
                        Ok(reply)
                    }
                    #[cfg(target_os = "linux")]
                    Request::OfferDraftSet { count, instruction } => {
                        let message =
                            wire::draft_set_prompt(count, &instruction).ok_or(Fault::Denied)?;
                        let (offer, reply) =
                            chats.offer(&target, window, chat::Start::Draft { count, message })?;
                        view.offer = Some(offer);
                        Ok(reply)
                    }
                    #[cfg(target_os = "linux")]
                    Request::PrepareResume { session, message } => {
                        if target.archive.is_none() {
                            return Err(Fault::Unsupported);
                        }
                        if !cataly_core::valid_session(&session) || !chat::plain(&message) {
                            return Err(Fault::Denied);
                        }
                        sessions::reserve(
                            starting(&slots) + checks.starting(),
                            false,
                            memory::available,
                        )?;
                        let mut lease = budget.enter().ok_or(Fault::Capacity)?;
                        if !lease.resize(16 << 20) {
                            return Err(Fault::MemoryPressure);
                        }
                        let source = Box::new(Continuation::load(
                            records,
                            &session,
                            target.endpoint.port,
                            &target.endpoint.model,
                        )?);
                        let text = source.preview(&message)?;
                        let digest = wire::review_digest(text.as_bytes());
                        lease.resize(2 * wire::MAX_TEXT as u64);
                        view.resume = Some(Box::new(native::Resume {
                            revision: id,
                            digest,
                            message,
                            source,
                            lease,
                        }));
                        Ok(Reply::ReviewBundle {
                            revision: id,
                            sha256: digest,
                            bytes: text.len() as u64,
                            text,
                        })
                    }
                    #[cfg(target_os = "linux")]
                    Request::OfferResume { revision, sha256 } => {
                        let prepared = view
                            .resume
                            .take()
                            .filter(|p| p.revision == revision && p.digest == sha256)
                            .ok_or(Fault::Changed)?;
                        let (offer, reply) =
                            chats.offer(&target, window, chat::Start::Resume(prepared))?;
                        view.offer = Some(offer);
                        Ok(reply)
                    }
                    #[cfg(target_os = "linux")]
                    Request::PrepareContext {
                        source,
                        instruction,
                    } => {
                        if target.archive.is_some() {
                            return Err(Fault::Unsupported);
                        }
                        sessions::reserve(
                            starting(&slots) + checks.starting(),
                            false,
                            memory::available,
                        )?;
                        let mut lease = budget.enter().ok_or(Fault::Capacity)?;
                        let branch = matches!(source, wire::ContextSource::Branch { .. });
                        if !lease.resize(if branch { 16 << 20 } else { 1 << 20 }) {
                            return Err(Fault::MemoryPressure);
                        }
                        let parent = if let wire::ContextSource::Delegate { session, .. } = &source
                        {
                            Some(find(session)?.as_ref())
                        } else {
                            None
                        };
                        let text = context::prepare(
                            &source,
                            &instruction,
                            parent,
                            checks,
                            window,
                            view.generation,
                        )?;
                        let digest = wire::review_digest(text.as_bytes());
                        lease.resize(text.len() as u64);
                        view.context = Some(action::Prepared {
                            bundle: Bundle {
                                revision: id,
                                digest,
                                text: text.clone(),
                            },
                            origin: action::Origin { source, lease },
                        });
                        Ok(Reply::ReviewBundle {
                            revision: id,
                            sha256: digest,
                            bytes: text.len() as u64,
                            text,
                        })
                    }
                    #[cfg(target_os = "linux")]
                    Request::OfferContext { revision, sha256 } => {
                        let prepared = view
                            .context
                            .take()
                            .filter(|p| p.bundle.revision == revision && p.bundle.digest == sha256)
                            .ok_or(Fault::Changed)?;
                        let (approval, reply) =
                            chats.offer(&target, window, chat::Start::Context(prepared))?;
                        view.offer = Some(approval);
                        Ok(reply)
                    }
                    Request::OfferChat { previous, message } => {
                        view.offer = None;
                        let (approval, reply) = chats.offer(
                            &target,
                            window,
                            chat::Start::Chat { previous, message },
                        )?;
                        view.offer = Some(approval);
                        Ok(reply)
                    }
                    #[cfg(target_os = "linux")]
                    Request::OfferSavedChat { message } => {
                        view.offer = None;
                        let (approval, reply) =
                            chats.offer(&target, window, chat::Start::Saved(message))?;
                        view.offer = Some(approval);
                        Ok(reply)
                    }
                    Request::ForgetTurn { session, version } => {
                        let info = find(&session)?.info();
                        if info.phase != TurnPhase::Finished || info.version != version {
                            return Err(Fault::Busy);
                        }
                        if info.cause == Some(Fault::Cleanup) || info.storage_failed {
                            return Err(Fault::Cleanup);
                        }
                        let pos = slots
                            .iter()
                            .position(|s| s.job.session == session)
                            .ok_or(Fault::UnknownSession)?;
                        if let Some(owner) = slots.remove(pos).owner {
                            owner.join().map_err(|_| {
                                owner_failed = true;
                                Fault::Cleanup
                            })?;
                        }
                        changes.changed();
                        Ok(Reply::Acknowledged { id: session })
                    }
                    #[cfg(target_os = "linux")]
                    Request::StageDraft {
                        session,
                        version,
                        path,
                    } => find(&session)?.stage_draft(view, window, version, vec![path]),
                    #[cfg(target_os = "linux")]
                    Request::StageDraftSet {
                        session,
                        version,
                        paths,
                    } => {
                        if paths.len() < 2 {
                            return Err(Fault::Denied);
                        }
                        find(&session)?.stage_draft(view, window, version, paths)
                    }
                    #[cfg(target_os = "linux")]
                    Request::ReadEdits { session } => {
                        let job = find(&session)?;
                        if job.window != window || job.project_generation != view.generation {
                            return Err(Fault::Changed);
                        }
                        let mut state = job.lock();
                        if !state.turn.success() || state.storage_failed {
                            return Err(Fault::Denied);
                        }
                        Ok(state
                            .proposal
                            .as_mut()
                            .ok_or(Fault::Denied)?
                            .preview(session))
                    }
                    #[cfg(target_os = "linux")]
                    Request::OfferApply {
                        session,
                        sha256,
                        indices,
                    } => {
                        view.offer = None;
                        let job = find(&session)?;
                        if job.window != window || job.project_generation != view.generation {
                            return Err(Fault::Changed);
                        }
                        if slots.iter().any(|s| s.job.lock().storage_failed) {
                            return Err(Fault::Storage);
                        }
                        let (decision, reply) = apply::Decision::issue(
                            job,
                            checks,
                            writer.as_ref().map_err(|e| *e)?,
                            sha256,
                            indices,
                        )?;
                        view.applying = Some(decision);
                        Ok(reply)
                    }
                    #[cfg(target_os = "linux")]
                    Request::DecideApply { session, input } => {
                        let permission = pending_apply.ok_or(Fault::Denied)?;
                        let job = find(&session)?;
                        if job.window != window || job.project_generation != view.generation {
                            return Err(Fault::Changed);
                        }
                        permission.consume(
                            job,
                            &input,
                            writer.as_ref().map_err(|e| *e)?,
                            checks,
                            channel,
                        )
                    }
                    Request::OfferTurn { revision, sha256 } => {
                        view.offer = None;
                        let project = view.project.as_ref().ok_or(Fault::Denied)?;
                        view.preview
                            .as_ref()
                            .filter(|b| b.revision == revision && b.digest == sha256)
                            .ok_or(Fault::Changed)?;
                        project.verify_review(revision, sha256)?;
                        let session = session_id().map_err(|_| Fault::Unavailable)?;
                        #[cfg(target_os = "linux")]
                        let phrase = if project.editing() {
                            format!(
                                "EDIT-ONCE {}",
                                &session_id().map_err(|_| Fault::Unavailable)?[..8]
                            )
                        } else {
                            super::phrase()?
                        };
                        #[cfg(target_os = "macos")]
                        let phrase = super::phrase()?;
                        let mut destination = format!(
                            "{} · 127.0.0.1:{} · {}\nOMP {:?} · {GUARD} {:?}",
                            project.root(),
                            target.endpoint.port,
                            target.endpoint.model,
                            target.engine,
                            target.guard
                        );
                        if let Some(dir) = &target.archive {
                            destination.push_str(&format!(
                                "\nOMP 기록 저장: {dir:?} · 검토 자료와 응답 포함"
                            ));
                        }
                        #[cfg(target_os = "linux")]
                        if project.editing() {
                            destination.push_str(
                            "\n수정안 생성 · 선택한 파일의 전체 내용 전송 · 원본 반영은 별도 승인",
                        );
                        }
                        view.offer = Some(Offer {
                            policy: target.policy()?,
                            prompt: None,
                            session: session.clone(),
                            phrase: phrase.clone(),
                            expires: Instant::now() + wire::APPROVAL_WINDOW,
                        });
                        Ok(Reply::TurnOffer {
                            session,
                            phrase,
                            destination,
                            revision,
                            sha256,
                        })
                    }
                    Request::DecideTurn { session, input } => {
                        #[cfg(target_os = "linux")]
                        let mut permission = pending_turn.ok_or(Fault::Denied)?;
                        #[cfg(target_os = "macos")]
                        let permission = pending_turn.ok_or(Fault::Denied)?;
                        permission.policy.verify()?;
                        if !accepts_offer(
                            (&permission.session, &permission.phrase),
                            (&session, &input),
                            permission.expires,
                            Instant::now(),
                        ) {
                            return Err(Fault::Denied);
                        }
                        if occupied(
                            &slots,
                            #[cfg(target_os = "linux")]
                            checks,
                        ) >= capacity
                        {
                            return Err(Fault::Capacity);
                        }
                        #[cfg(target_os = "linux")]
                        let draft = permission.prompt.as_ref().map_or(0, |p| p.draft);
                        #[cfg(target_os = "linux")]
                        let mut delegated = false;
                        #[cfg(target_os = "linux")]
                        let mut resume = None;
                        #[cfg(target_os = "macos")]
                        let mut reservation = budget.enter().ok_or(Fault::Capacity)?;
                        #[cfg(target_os = "linux")]
                        let mut reservation = if let Some((source, mut lease)) =
                            permission.prompt.as_mut().and_then(|p| p.resume.take())
                        {
                            if !lease.resize(16 << 20) {
                                return Err(Fault::MemoryPressure);
                            }
                            source.verify(records)?;
                            resume = Some(source);
                            lease
                        } else if let Some(mut origin) =
                            permission.prompt.as_mut().and_then(|p| p.origin.take())
                        {
                            match &origin.source {
                                wire::ContextSource::Delegate { session, version } => {
                                    drop(find(session)?.confirmed_source(
                                        *version,
                                        window,
                                        view.generation,
                                    )?);
                                    delegated = true;
                                }
                                wire::ContextSource::Branch { .. } => {
                                    sessions::reserve(
                                        starting(&slots) + checks.starting(),
                                        false,
                                        memory::available,
                                    )?;
                                    if !origin.lease.resize(16 << 20) {
                                        return Err(Fault::MemoryPressure);
                                    }
                                    context::verify_branch(&origin.source)?;
                                }
                                wire::ContextSource::Check { session } => {
                                    checks.verify_source(session, window, view.generation)?
                                }
                            }
                            origin.lease
                        } else {
                            budget.enter().ok_or(Fault::Capacity)?
                        };
                        let continuing = permission
                            .prompt
                            .as_ref()
                            .is_some_and(|p| p.previous.is_some());
                        if let Some(prompt) = &permission.prompt {
                            chats.validate(window, prompt)?;
                        }
                        if !continuing && live_workers() >= capacity {
                            return Err(Fault::Capacity);
                        }
                        sessions::reserve(
                            launching(
                                &slots,
                                #[cfg(target_os = "linux")]
                                checks,
                            ),
                            !continuing,
                            memory::available,
                        )?;
                        // Never let a growing WatchTurns snapshot break the only
                        // control stream after work has already been accepted.
                        let roots: usize = slots.iter().map(|s| s.job.root.len()).sum();
                        let admit_root = |root: &str| {
                            if roots + root.len() > wire::WATCH_ROOT_BYTES {
                                Err(Fault::Capacity)
                            } else {
                                Ok(())
                            }
                        };
                        let (revision, digest, root, work) =
                            if let Some(prompt) = &permission.prompt {
                                #[cfg(target_os = "linux")]
                                let space = if resume.is_some() { 16 << 20 } else { 4 << 20 };
                                #[cfg(target_os = "macos")]
                                let space = 4 << 20;
                                if !reservation.resize(space) {
                                    return Err(Fault::MemoryPressure);
                                }
                                #[cfg(target_os = "macos")]
                                let root = format!("chat:{}", prompt.conversation);
                                #[cfg(target_os = "linux")]
                                let root = if let Some(plan) = &resume {
                                    let root = format!("resume:{}", plan.id);
                                    if slots.iter().any(|s| {
                                        s.job.root == root
                                            && s.job.lock().turn.phase() != Phase::Finished
                                    }) {
                                        return Err(Fault::Busy);
                                    }
                                    root
                                } else if draft != 0 {
                                    format!("draft:{}", prompt.conversation)
                                } else {
                                    format!("chat:{}", prompt.conversation)
                                };
                                admit_root(&root)?;
                                (id, prompt.digest, root, None)
                            } else {
                                let Bundle {
                                    revision,
                                    digest,
                                    text,
                                } = view.preview.take().ok_or(Fault::Denied)?;
                                let project = view.project.as_mut().ok_or(Fault::Denied)?;
                                #[cfg(target_os = "linux")]
                                let space = if project.editing() {
                                    EDIT_WORK
                                } else {
                                    4 << 20
                                };
                                #[cfg(target_os = "macos")]
                                let space = 4 << 20;
                                if !reservation.resize(space) {
                                    return Err(Fault::MemoryPressure);
                                }
                                admit_root(project.root())?;
                                project.verify_review(revision, digest)?;
                                (
                                    revision,
                                    digest,
                                    project.root().to_owned(),
                                    Some((project.detach_review()?, text)),
                                )
                            };
                        let job = Arc::new(Job {
                            #[cfg(target_os = "linux")]
                            delegated,
                            #[cfg(target_os = "linux")]
                            draft,
                            session,
                            root,
                            window,
                            policy: permission.policy,
                            #[cfg(target_os = "linux")]
                            project_generation: view.generation,
                            #[cfg(target_os = "linux")]
                            terminal: std::sync::Condvar::new(),
                            changes: changes.clone(),
                            cancel: Notify::new(),
                            state: Mutex::new(State::new(reservation)),
                        });
                        let tty = File::from(OwnedFd::from(
                            channel.try_clone().map_err(|_| Fault::Unavailable)?,
                        ));
                        let scheduler = runtime(&mut engine, &observer)?;
                        writer
                            .as_ref()
                            .map_err(|e| *e)?
                            .reserve(1 + usize::from(target.archive.is_some()))?;
                        #[cfg(target_os = "linux")]
                        let receipt = match resume.as_deref() {
                            Some(plan) => journal::start_resume(
                                records,
                                &job.session,
                                revision,
                                digest,
                                &target,
                                plan,
                            ),
                            None => {
                                journal::start(records, &job.session, revision, digest, &target)
                            }
                        };
                        #[cfg(target_os = "macos")]
                        let receipt =
                            journal::start(records, &job.session, revision, digest, &target);
                        let receipt = receipt.map_err(|_| {
                            journal_failed = true;
                            Fault::Storage
                        })?;
                        writer
                            .as_ref()
                            .map_err(|e| *e)?
                            .verify()
                            .inspect_err(|_| journal_failed = true)?;
                        scheduler.monitor.register(&job);
                        if let Some(prompt) = permission.prompt {
                            chats.submit(
                                scheduler,
                                target.clone(),
                                prompt.conversation,
                                prompt.previous,
                                Input {
                                    id: job.session.clone(),
                                    #[cfg(target_os = "linux")]
                                    digest: prompt.digest,
                                    #[cfg(target_os = "linux")]
                                    resume,
                                    text: prompt.text,
                                    job: job.clone(),
                                    receipt,
                                    tty,
                                    expires: permission.expires,
                                },
                            )?;
                            let info = job.info();
                            slots.push(Slot { job, owner: None });
                            changes.changed();
                            return Ok(Reply::Turn(info));
                        }
                        let (source, text) = work.ok_or(Fault::Protocol)?;
                        let worker = job.clone();
                        let target = target.clone();
                        let owner = scheduler.spawn(async move {
                            struct Exit(Arc<Job>);
                            impl Drop for Exit {
                                fn drop(&mut self) {
                                    self.0.owner_lost();
                                }
                            }
                            let _exit = Exit(worker.clone());
                            let result = {
                                let grant = Grant {
                                    project: &source,
                                    revision,
                                    digest,
                                    expires: permission.expires,
                                    tty,
                                    live: Some((&worker, &receipt)),
                                    policy: Some(&worker.policy),
                                };
                                target
                                    .run(&worker.session, &text, &grant, &AtomicBool::new(false))
                                    .await
                            };
                            drop(text);
                            // Staging a diff and syncing the receipt may block. Keep
                            // the job alive until the blocking owner actually exits.
                            let _ = tokio::task::spawn_blocking(move || {
                                worker.complete(result, receipt, source)
                            })
                            .await;
                        });
                        let info = job.info();
                        slots.push(Slot {
                            job,
                            owner: Some(owner),
                        });
                        changes.changed();
                        Ok(Reply::Turn(info))
                    }
                    request => {
                        if matches!(
                            request,
                            Request::Open { .. }
                                | Request::PrepareEdit { .. }
                                | Request::PrepareReview { .. }
                                | Request::Baseline { .. }
                                | Request::Compare { .. }
                                | Request::ReleaseReview { .. }
                        ) {
                            view.preview = None;
                            view.offer = None;
                        }
                        #[cfg(target_os = "linux")]
                        let opening = matches!(request, Request::Open { .. });
                        #[cfg(target_os = "linux")]
                        let reply = match request {
                            Request::PrepareEdit { paths, instruction } => view
                                .project
                                .as_mut()
                                .ok_or(Fault::Denied)?
                                .prepare_edit(paths, &instruction, id)?,
                            other => crate::ipc::files(&mut view.project, other, id)?,
                        };
                        #[cfg(target_os = "macos")]
                        let reply = crate::ipc::files(&mut view.project, request, id)?;
                        #[cfg(target_os = "linux")]
                        if opening {
                            view.generation = id;
                        }
                        if let Reply::ReviewBundle {
                            revision,
                            sha256,
                            text,
                            ..
                        } = &reply
                        {
                            view.preview = Some(Bundle {
                                revision: *revision,
                                digest: *sha256,
                                text: text.clone(),
                            });
                        }
                        Ok(reply)
                    }
                }
            });
            if matches!(reply, Ok(Reply::WindowClosed { .. })) && views.len() == 0 {
                // With no view a refresh would be rejected as Changed.
                changes.unsubscribe();
            }
            // A final ForgetTurn or ForgetCheck, or an approval that failed
            // after starting the scheduler, can leave no owner.
            retire(
                &mut engine,
                &slots,
                &chats,
                #[cfg(target_os = "linux")]
                checks,
                journal_failed || owner_failed,
            );
            reply
        };
    let connected = |channel: &UnixStream| control::connected(channel, &changes, &observer);
    #[cfg(target_os = "macos")]
    let result = crate::ipc::serve_from(channel, 1, || connected(channel), &mut dispatch);
    #[cfg(target_os = "linux")]
    let mut result = crate::ipc::serve_from(
        channel,
        1,
        || connected(channel),
        |request, id| dispatch(request, id, false, &mut checks),
    );
    #[cfg(target_os = "linux")]
    checks.stop();
    let _ = channel.shutdown(std::net::Shutdown::Both);
    // macOS has neither a standby connection nor an archive to drain into.
    #[cfg(target_os = "macos")]
    for slot in &slots {
        slot.job.stop();
    }
    // One deadline for standby handoff and draining an already approved
    // response. Neither a new window nor a second process can extend it.
    #[cfg(target_os = "linux")]
    let grace = Instant::now() + std::time::Duration::from_secs(3);
    #[cfg(target_os = "linux")]
    if let Some(spare) = standby.filter(|_| !detached.get()) {
        let mut frame = wire::Deadline::new(&spare, grace);
        if let Ok(Request::ResumeTurns) = wire::receive(&mut frame, 1)
            && let Ok(snapshot) = dispatch(Request::ResumeTurns, 1, true, &mut checks)
            && wire::respond(&mut frame, 1, snapshot).is_ok()
        {
            result = crate::ipc::serve_from(
                &spare,
                2,
                || connected(&spare),
                |request, id| dispatch(request, id, true, &mut checks),
            );
        }
    }
    #[cfg(target_os = "linux")]
    let drain_archive = detached.get() && result.is_ok();
    #[cfg(target_os = "macos")]
    let drain_archive = false;
    #[cfg(target_os = "linux")]
    if !drain_archive {
        // Explicit last CloseWindow, protocol faults and revocations do not
        // receive a grace period. On a crash only a response already arriving
        // may drain into a previously opted-in archive. Never start a new POST.
        let drain = target.archive.is_some() && result.is_ok() && !revoked && views.len() != 0;
        for slot in &slots {
            if !drain || !slot.job.lock().turn.can_drain() {
                slot.job.stop();
            }
        }
        if drain {
            for slot in &slots {
                let Some(left) = grace.checked_duration_since(Instant::now()) else {
                    break;
                };
                let job = &slot.job;
                let _finished = job
                    .terminal
                    .wait_timeout_while(job.lock(), left, |s| s.turn.phase() == Phase::Responding);
            }
            for slot in &slots {
                slot.job.stop();
            }
        }
    }
    debug_assert!(!drain_archive || target.archive.is_some());
    let mut cleanup_failed = chats.shutdown(drain_archive);
    #[cfg(target_os = "linux")]
    {
        cleanup_failed |= checks.shutdown();
    }
    for slot in slots {
        cleanup_failed |= slot.owner.is_some_and(|owner| owner.join().is_err())
            || slot.job.lock().cause == Some(Fault::Cleanup);
    }
    if cleanup_failed {
        return Err(io::Error::other("unconfirmed review cleanup"));
    }
    result
}
