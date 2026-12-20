//! One review generation. A stop request is not evidence of cancellation.
use crate::{Connection, Execution, Outcome, Snapshot, Storage};
use std::time::Instant;

/// The host has already consumed this one-use offer and checked its owner.
pub fn accepts_offer<T: PartialEq>(
    expected: (T, &str),
    supplied: (T, &str),
    expires: Instant,
    now: Instant,
) -> bool {
    expected == supplied && now < expires
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Phase {
    Starting,
    Sending,
    Responding,
    Stopping,
    Finished,
}

pub struct Turn {
    limit: usize,
    phase: Phase,
    started: bool,
    version: u64,
    text: String,
    confirmed_prefix: usize,
    success: bool,
    missing_tail: bool,
    disconnected: bool,
}

impl Turn {
    pub fn new(limit: usize) -> Self {
        Self {
            limit,
            phase: Phase::Starting,
            started: false,
            version: 1,
            text: String::new(),
            confirmed_prefix: 0,
            success: false,
            missing_tail: false,
            disconnected: false,
        }
    }

    pub fn phase(&self) -> Phase {
        self.phase
    }

    pub fn started(&self) -> bool {
        self.started
    }

    pub fn version(&self) -> u64 {
        self.version
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    /// This generation never inherits the replacement controller's authority.
    pub fn disconnect(&mut self) {
        self.disconnected = true;
    }

    /// A completed response proves neither the downstream action nor storage.
    pub fn snapshot(&self, awaiting_approval: bool, storage: Storage) -> Snapshot {
        let (execution, outcome) = match self.phase {
            Phase::Starting => (Execution::Waiting, Outcome::Pending),
            Phase::Sending if awaiting_approval => (Execution::AwaitingApproval, Outcome::Pending),
            Phase::Sending | Phase::Responding => (Execution::Running, Outcome::Pending),
            Phase::Stopping => (Execution::Stopping, Outcome::Pending),
            Phase::Finished if self.success => (Execution::Ended, Outcome::Succeeded),
            Phase::Finished if !self.started => (Execution::Ended, Outcome::Unknown),
            Phase::Finished => (Execution::Unconfirmed, Outcome::Unknown),
        };
        Snapshot {
            connection: if self.disconnected {
                Connection::Disconnected
            } else {
                Connection::Connected
            },
            execution,
            outcome,
            storage,
        }
    }

    pub fn begin(&mut self) -> bool {
        if self.phase != Phase::Starting || self.disconnected {
            return false;
        }

        self.phase = Phase::Sending;
        self.started = true;
        self.version += 1;
        true
    }

    pub fn append(&mut self, delta: &str) -> bool {
        if !matches!(self.phase, Phase::Sending | Phase::Responding)
            || self.missing_tail
            || delta.is_empty()
            || delta.len() > self.limit - self.text.len()
            || delta.contains('\0')
        {
            return false;
        }

        // Keep geometric growth without letting String round past the turn's limit.
        let needed = self.text.len() + delta.len();
        let capacity = self.text.capacity();
        if needed > capacity {
            let target = capacity.saturating_mul(2).max(needed).min(self.limit);
            self.text.reserve_exact(target - self.text.len());
        }
        self.text.push_str(delta);
        self.phase = Phase::Responding;
        self.version += 1;
        true
    }

    /// Once a fragment was lost, later deltas cannot fill in its byte range.
    pub fn mark_missing(&mut self) {
        if self.started && self.phase != Phase::Finished {
            self.missing_tail = true;
        }
    }

    pub fn missing_from(&self) -> Option<u64> {
        self.missing_tail.then_some(self.text.len() as u64)
    }

    /// Only an already arriving, uninterrupted response can drain.
    pub fn can_drain(&self) -> bool {
        self.phase == Phase::Responding && !self.missing_tail
    }

    /// Only reclaim unused capacity; never invalidate a version or discard text.
    pub fn reclaim(&mut self) {
        if self.phase == Phase::Finished {
            self.text.shrink_to_fit();
        }
    }

    pub fn stop(&mut self) -> bool {
        if matches!(self.phase, Phase::Stopping | Phase::Finished) {
            return false;
        }

        self.phase = Phase::Stopping;
        self.version += 1;
        true
    }

    pub fn finish(&mut self, confirmed: Option<String>) -> bool {
        if self.phase == Phase::Finished {
            return false;
        }

        if let Some(text) = confirmed {
            if !self.started
                || self.missing_tail
                || text.len() > self.limit
                || text.contains('\0')
                || text.trim().is_empty()
            {
                return false;
            }

            // A pin contains the end of the original prefix, not a copy. Keep
            // exactly the common prefix, even if a later block was replaced.
            self.confirmed_prefix = self
                .text
                .bytes()
                .zip(text.bytes())
                .take_while(|(a, b)| a == b)
                .count();
            self.text = if text.capacity() > self.limit {
                text.into_boxed_str().into_string()
            } else {
                text
            };
            self.success = true;
        }

        self.phase = Phase::Finished;
        self.version += 1;
        true
    }

    pub fn success(&self) -> bool {
        self.success
    }

    /// Resolve a trusted pin captured with the exact version and byte length.
    /// Earlier lengths aren't recorded: only append-only history is safe to reuse.
    pub fn prefix(&self, version: u64, bytes: usize) -> Option<&str> {
        if version == self.version {
            return (bytes == self.text.len()).then_some(self.text.as_str());
        }
        if version == 0
            || version > self.version
            || (self.phase == Phase::Finished && (!self.success || bytes > self.confirmed_prefix))
        {
            return None;
        }

        self.text.get(..bytes)
    }

    pub fn read(&self, version: u64, offset: usize, max_bytes: usize) -> Option<&str> {
        if version != self.version || max_bytes == 0 || !self.text.is_char_boundary(offset) {
            return None;
        }

        let len = self.text.len();
        let mut end = offset + max_bytes.min(len - offset);
        while !self.text.is_char_boundary(end) {
            end -= 1;
        }

        if end == offset && offset != len {
            return None;
        }

        Some(&self.text[offset..end])
    }
}

#[cfg(test)]
mod tests {
    use super::{Phase, Turn};

    #[test]
    fn offer_requires_the_same_scope_and_phrase_strictly_before_expiry() {
        use std::time::{Duration, Instant};
        let now = Instant::now();
        let expires = now + Duration::from_secs(1);
        let offered = ((1, "original"), "one-use");
        for (supplied, at, valid) in [
            (offered, now, true),
            (offered, expires, false),
            (((2, "original"), "one-use"), now, false),
            (((1, "changed"), "one-use"), now, false),
            (((1, "original"), ""), now, false),
        ] {
            assert_eq!(super::accepts_offer(offered, supplied, expires, at), valid);
        }
    }

    #[test]
    fn reclaim_preserves_the_only_partial_response_and_its_version() {
        let mut turn = Turn::new(128);
        assert!(turn.begin());
        assert!(turn.append("01234567"));
        assert!(turn.append("!"));
        assert!(turn.finish(None));
        let version = turn.version();
        turn.reclaim();
        assert_eq!(turn.text.capacity(), turn.text.len());
        assert_eq!(turn.read(version, 0, 128), Some("01234567!"));
        assert!(!turn.success());
    }

    #[test]
    fn stop_before_begin_blocks_sending_and_confirmation() {
        let mut turn = Turn::new(8);
        assert_eq!(turn.phase(), Phase::Starting);
        assert_eq!(turn.version(), 1);
        assert!(!turn.append("draft"));
        assert_eq!(turn.version(), 1);

        assert!(turn.stop());
        assert_eq!(turn.phase(), Phase::Stopping);
        assert!(!turn.stop());
        assert!(!turn.begin());
        assert!(!turn.append("draft"));
        assert!(!turn.finish(Some("result".into())));
        assert!(!turn.started());
        assert_eq!(turn.phase(), Phase::Stopping);
        assert_eq!(turn.version(), 2);

        assert!(turn.finish(None));
        assert_eq!(turn.phase(), Phase::Finished);
        assert!(!turn.success());
        assert!(!turn.stop());
        assert!(!turn.finish(None));
        assert_eq!(turn.version(), 3);
    }

    #[test]
    fn retained_capacity_is_bounded_for_uneven_appends_and_oversized_buffers() {
        let mut turn = Turn::new(17);
        assert!(turn.begin());
        assert_eq!(turn.text.capacity(), 0);
        for delta in ["123456789", "é", "abc", "def"] {
            assert!(turn.append(delta));
            assert!(turn.text.capacity() <= 17);
        }
        assert_eq!(turn.text(), "123456789éabcdef");

        let mut answer = String::with_capacity(1024);
        answer.push_str("정답");
        assert!(turn.finish(Some(answer)));
        assert_eq!(turn.text(), "정답");
        assert_eq!(turn.text.capacity(), turn.text.len());

        let mut tiny = Turn::new(1);
        assert!(tiny.begin());
        assert!(tiny.append("a"));
        assert_eq!(tiny.text.capacity(), 1);
    }

    #[test]
    fn pins_preserve_utf8_prefixes_through_append_stop_and_confirmation() {
        let mut turn = Turn::new(7);
        assert_eq!(turn.prefix(1, 0), Some(""));
        assert!(turn.begin());
        assert!(turn.append("aé"));
        let first = turn.version();
        assert_eq!(turn.prefix(first, 1), None);
        assert_eq!(turn.prefix(first, 3), Some("aé"));
        assert!(turn.append("\u{20000}"));
        let last = turn.version();
        assert_eq!(turn.prefix(0, 0), None);
        assert_eq!(turn.prefix(1, 0), Some(""));
        assert_eq!(turn.prefix(first, 2), None);
        assert_eq!(turn.prefix(first, 3), Some("aé"));
        assert_eq!(turn.prefix(first, 8), None);
        assert_eq!(turn.prefix(last + 1, 7), None);
        assert_eq!(turn.prefix(last, 3), None);
        assert_eq!(turn.prefix(last, 7), Some("aé\u{20000}"));

        assert!(turn.stop());
        let stopped = turn.version();
        assert_eq!(turn.prefix(first, 3), Some("aé"));
        assert_eq!(turn.prefix(last, 7), Some("aé\u{20000}"));
        assert!(turn.finish(Some("aé\u{20000}".into())));
        assert_eq!(turn.prefix(first, 3), Some("aé"));
        assert_eq!(turn.prefix(last, 7), Some("aé\u{20000}"));
        assert_eq!(turn.prefix(stopped, 7), Some("aé\u{20000}"));
        assert_eq!(turn.prefix(turn.version(), 7), Some("aé\u{20000}"));
    }

    #[test]
    fn confirmation_preserves_only_intact_pins_and_storage_is_independent() {
        use crate::{Connection, Execution, Outcome, Storage};
        let mut turn = Turn::new(32);
        assert!(turn.begin());
        assert_eq!(
            turn.snapshot(true, Storage::Unconfirmed).execution,
            Execution::AwaitingApproval
        );
        assert!(turn.append("한"));
        let first = turn.version();
        assert!(turn.append("글"));
        let second = turn.version();
        assert!(turn.stop());
        assert_eq!(
            turn.snapshot(false, Storage::Unconfirmed).outcome,
            Outcome::Pending
        );
        assert!(turn.finish(Some("한길".into())));
        turn.disconnect();
        turn.reclaim();
        assert_eq!(turn.prefix(first, 3), Some("한"));
        assert_eq!(turn.prefix(second, 6), None);
        let evidence = turn.snapshot(false, Storage::Failed);
        assert_eq!(evidence.connection, Connection::Disconnected);
        assert_eq!(evidence.execution, Execution::Ended);
        assert_eq!(evidence.outcome, Outcome::Succeeded);
        assert_eq!(evidence.storage, Storage::Failed);
    }

    #[test]
    fn lost_fragment_fences_later_deltas_and_confirmation() {
        let mut turn = Turn::new(12);
        assert!(turn.begin());
        assert!(turn.append("안녕"));
        turn.mark_missing();
        assert!(!turn.append("!"));
        assert!(!turn.finish(Some("안녕!".into())));
        assert!(turn.finish(None));
        assert_eq!(turn.missing_from(), Some(6));
        assert!(!turn.success());
    }

    #[test]
    fn reads_bind_to_version_and_fit_whole_utf8_characters() {
        let mut turn = Turn::new(7);
        assert!(turn.begin());
        assert_eq!(turn.phase(), Phase::Sending);
        assert!(!turn.begin());
        assert!(turn.append("aé"));
        let previous = turn.version();
        assert!(turn.append("\u{20000}"));
        assert_eq!(turn.phase(), Phase::Responding);
        let version = turn.version();
        assert_eq!(version, previous + 1);

        assert!(!turn.append(""));
        assert!(!turn.append("b"));
        assert_eq!(turn.version(), version);
        assert_eq!(turn.read(previous, 0, 7), None);
        assert_eq!(turn.read(version, 0, 2), Some("a"));
        assert_eq!(turn.read(version, 1, 1), None);
        assert_eq!(turn.read(version, 1, 5), Some("é"));
        assert_eq!(turn.read(version, 2, 7), None);
        assert_eq!(turn.read(version, 3, usize::MAX), Some("\u{20000}"));
        assert_eq!(turn.read(version, 7, 1), Some(""));
        assert_eq!(turn.read(version, 7, 0), None);
        assert_eq!(turn.read(version, 8, 1), None);
    }

    #[test]
    fn confirmed_result_overwrites_draft_after_stop() {
        let mut turn = Turn::new(8);
        assert!(turn.begin());
        assert!(!turn.append("a\0b"));
        assert_eq!(turn.phase(), Phase::Sending);
        assert!(turn.append("draft"));
        let draft_version = turn.version();
        assert!(turn.stop());
        let stopped_version = turn.version();
        assert_eq!(stopped_version, draft_version + 1);
        assert_eq!(turn.read(draft_version, 0, 8), None);
        assert!(!turn.append("!"));

        for invalid in ["", " \u{2003}", "a\0b", "too long!"] {
            assert!(!turn.finish(Some(invalid.into())));
        }
        assert_eq!(turn.phase(), Phase::Stopping);
        assert_eq!(turn.version(), stopped_version);
        assert_eq!(turn.text(), "draft");
        assert!(!turn.success());

        assert!(turn.finish(Some("정답".into())));
        assert_eq!(turn.phase(), Phase::Finished);
        assert!(turn.started());
        assert!(turn.success());
        assert_eq!(turn.text(), "정답");
        assert_eq!(turn.version(), stopped_version + 1);
        assert_eq!(turn.read(stopped_version, 0, 8), None);
        assert_eq!(turn.prefix(draft_version, 5), None);
        assert_eq!(turn.prefix(stopped_version, 5), None);
        assert_eq!(turn.prefix(turn.version(), 6), Some("정답"));
        assert!(!turn.finish(Some("other".into())));
        assert_eq!(turn.text(), "정답");
    }

    #[test]
    fn error_finish_keeps_partial_text() {
        let mut turn = Turn::new(8);
        assert!(turn.begin());
        assert!(turn.append("partial"));
        let version = turn.version();

        assert!(turn.finish(None));
        assert_eq!(turn.phase(), Phase::Finished);
        assert!(turn.started());
        assert!(!turn.success());
        assert_eq!(turn.text(), "partial");
        assert_eq!(turn.version(), version + 1);
        assert_eq!(turn.read(version, 0, 8), None);
        assert_eq!(turn.read(turn.version(), 0, 8), Some("partial"));
        assert_eq!(turn.prefix(version, 7), None);
        assert_eq!(turn.prefix(turn.version(), 7), Some("partial"));
    }
}
