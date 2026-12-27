use std::fmt::{self, Write};
use std::time::{Duration, Instant};

use super::{Fault, MAX_COMPARE_FILE, MAX_TEXT};
use similar::{DiffableStr, TextDiff};

const MAX_LINES: usize = 8192;
const SEARCH_BUDGET: Duration = Duration::from_millis(100);

// Bound tokenization before similar allocates line slices. Count line starts
// so CRLF counts once and an unterminated last line still counts.
pub(super) fn check_file(text: &str) -> Result<(), Fault> {
    if text.len() > MAX_COMPARE_FILE {
        return Err(Fault::TooLarge);
    }
    // Every line consumes at least one byte. Small inputs don't need an
    // extra scan before tokenization.
    if text.len() <= MAX_LINES {
        return Ok(());
    }
    let mut lines = 0;
    let mut previous = b'\n';
    for byte in text.bytes() {
        if previous == b'\n' || (previous == b'\r' && byte != b'\n') {
            lines += 1;
            if lines > MAX_LINES {
                return Err(Fault::TooLarge);
            }
        }
        previous = byte;
    }
    Ok(())
}

struct BoundedDiff(String);

impl Write for BoundedDiff {
    fn write_str(&mut self, text: &str) -> fmt::Result {
        if text.len() > MAX_TEXT - self.0.len() {
            return Err(fmt::Error);
        }
        self.0.push_str(text);
        Ok(())
    }
}

/// The baseline already passed `check_file`. Only the different, freshly
/// read side needs validation. Bound the patch independently of its inputs.
pub(super) fn render_file(before: &str, after: &str) -> Result<String, Fault> {
    check_file(after)?;
    unified(before, after, SEARCH_BUDGET)
}

// Myers searches the middle after peeling equal ends. Replacing mismatched
// pairs and inserting/deleting the unpaired tail gives an upper bound on D.
// Skip the clock for bounded work: a full 512-line replacement or up to
// 32 scattered replacements in an 8192-line file. Larger edits still get
// the search budget, not a new size limit.
fn small_search(mut a: &[&str], mut b: &[&str]) -> bool {
    const WORK: usize = 1 << 20;
    if (a.len() + b.len()).pow(2) <= WORK {
        return true;
    }
    let prefix = a.iter().zip(b).take_while(|(x, y)| x == y).count();
    a = &a[prefix..];
    b = &b[prefix..];
    let suffix = a
        .iter()
        .rev()
        .zip(b.iter().rev())
        .take_while(|(x, y)| x == y)
        .count();
    a = &a[..a.len() - suffix];
    b = &b[..b.len() - suffix];
    if a.is_empty() || b.is_empty() {
        return true;
    }

    let span = a.len() + b.len();
    let mut edits = a.len().abs_diff(b.len());
    for (x, y) in a.iter().zip(b) {
        if x != y {
            edits += 2;
            if span * edits > WORK {
                return false;
            }
        }
    }
    true
}

fn unified(before: &str, after: &str, budget: Duration) -> Result<String, Fault> {
    let old = before.tokenize_lines();
    let new = after.tokenize_lines();
    let mut config = TextDiff::configure();
    let deadline = (!small_search(&old, &new)).then(|| Instant::now() + budget);
    if let Some(end) = deadline {
        config.deadline(end);
    }
    let diff = config.newline_terminated(true).diff_slices(&old, &new);
    // similar can return a coarse delete/insert on timeout. Never let
    // scheduling change the displayed patch.
    if deadline.is_some_and(|end| Instant::now() >= end) {
        return Err(Fault::TooLarge);
    }
    let mut unified = diff.unified_diff();
    unified.context_radius(3).header("before", "after");
    let mut output = BoundedDiff(String::new());
    write!(output, "{unified}").map_err(|_| Fault::TooLarge)?;
    Ok(output.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn final_newline_only_change_preserves_hangul() {
        assert_eq!(
            render_file("한글", "한글\n").unwrap(),
            "--- before\n+++ after\n@@ -1 +1 @@\n-한글\n\\ No newline at end of file\n+한글\n"
        );
    }

    #[test]
    fn context_keeps_three_lines_and_original_endings() {
        let before = "0\r\n1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n";
        let after = before.replace('4', "넷");
        assert_eq!(
            render_file(before, &after).unwrap(),
            concat!(
                "--- before\n+++ after\n@@ -2,7 +2,7 @@\n",
                " 1\r\n 2\r\n 3\r\n-4\r\n+넷\r\n 5\r\n 6\r\n 7\r\n"
            )
        );
    }

    #[test]
    fn line_limit_counts_lone_cr_and_unterminated_tail() {
        let crlf = "\r\n".repeat(MAX_LINES);
        check_file(&crlf).unwrap();
        let removed = render_file(&crlf, "").unwrap();
        assert_eq!(removed.matches("-\r\n").count(), MAX_LINES);
        let excess = "\r".repeat(MAX_LINES) + "끝";
        assert_eq!(check_file(&excess), Err(Fault::TooLarge));
        assert_eq!(render_file("", &excess), Err(Fault::TooLarge));
    }

    #[test]
    fn byte_limit_includes_headers_and_rejects_instead_of_truncating() {
        let prefix = "--- before\n+++ after\n@@ -0,0 +1 @@\n+";
        let mut added = "a".repeat(MAX_TEXT - prefix.len() - "끝\n".len()) + "끝\n";
        let output = render_file("", &added).unwrap();
        assert_eq!(output.strip_prefix(prefix), Some(added.as_str()));
        added.insert(0, 'a');
        assert_eq!(render_file("", &added), Err(Fault::TooLarge));
    }

    #[test]
    fn expired_search_never_substitutes_a_different_patch() {
        let middle = "같음\r\n".repeat(MAX_LINES - 2);
        let before = format!("first\r\n{middle}last");
        let after = format!("처음\r\n{middle}끝");
        let patch = unified(&before, &after, Duration::ZERO).unwrap();
        assert_eq!(patch, render_file(&before, &after).unwrap());
        assert!(patch.contains("-first\r\n+처음\r\n"));
        assert!(patch.contains("-last\n\\ No newline at end of file\n+끝\n"));

        let before = "old\nkeep\n".repeat(1024);
        let after = "new\nkeep\n".repeat(1024);
        assert_eq!(
            unified(&before, &after, Duration::ZERO),
            Err(Fault::TooLarge)
        );
    }

    #[test]
    fn file_inputs_widen_only_the_input_byte_bound() {
        // 8192 lines of 254 B plus CRLF: 2 MiB exactly, past MAX_TEXT.
        // Unique endpoints keep the only minimal alignment in place.
        let line = "a".repeat(254) + "\r\n";
        let (old_first, old_last) = ("x".to_owned() + &line[1..], "y".to_owned() + &line[1..]);
        let before = format!("{old_first}{}{old_last}", line.repeat(MAX_LINES - 2));
        assert_eq!(before.len(), MAX_COMPARE_FILE);
        // Same-length edits: a 3 B Hangul character replaces 3 B on the first
        // line and one byte changes on the last, keeping exactly 2 MiB.
        let first = "끝".to_owned() + &line[3..];
        let last = "b".to_owned() + &line[1..];
        let after = format!("{first}{}{last}", line.repeat(MAX_LINES - 2));
        assert_eq!(after.len(), MAX_COMPARE_FILE);
        let context = format!(" {line}").repeat(3);
        assert_eq!(
            render_file(&before, &after).unwrap(),
            format!(
                "--- before\n+++ after\n@@ -1,4 +1,4 @@\n-{old_first}+{first}{context}\
                 @@ -8189,4 +8189,4 @@\n{context}-{old_last}+{last}"
            )
        );
        assert!(check_file(&before).is_ok());
        assert_eq!(check_file(&(before.clone() + "x")), Err(Fault::TooLarge));
        let lines = "\n".repeat(MAX_LINES + 1);
        assert_eq!(check_file(&lines), Err(Fault::TooLarge));
        assert_eq!(render_file("", &lines), Err(Fault::TooLarge));
        let bytes = before.clone() + "x";
        assert_eq!(render_file(&before, &bytes), Err(Fault::TooLarge));
        // A diff larger than MAX_TEXT is rejected, never truncated.
        assert_eq!(render_file(&before, ""), Err(Fault::TooLarge));
    }
}
