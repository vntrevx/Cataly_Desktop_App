//! Only the explicitly pinned baseline outlives a comparison. An edited
//! file is expected here; the root and each individual read must be stable.

use super::{Fault, MAX_COMPARE_FILE, Preview, Project, check_rel, diff, page};

pub(super) struct FileBaseline {
    baseline: u64,
    path: String,
    before: String,
}

impl Project {
    /// Reads a stable regular file of at most `MAX_COMPARE_FILE` bytes as
    /// whole UTF-8 lines; the byte bound is checked before allocating.
    fn capture_file(&self, path: &str) -> Result<String, Fault> {
        self.read_pinned(path, None, |file, total| {
            page::whole(file, total, MAX_COMPARE_FILE)
        })
        .map(|(_, text)| text)
    }

    pub(crate) fn baseline_file(&mut self, path: &str, id: u64) -> Result<u64, Fault> {
        if self.file.is_some() {
            return Err(Fault::Busy);
        }
        check_rel(path)?;
        let before = self.capture_file(path)?;
        diff::check_file(&before)?;
        self.file = Some(FileBaseline {
            baseline: id,
            path: path.to_owned(),
            before,
        });
        Ok(id)
    }

    /// Diffs the baseline against the file now at its path. Neither the
    /// current text nor the diff is retained; any fault keeps the baseline.
    /// A file equal to the baseline is never copied or validated again.
    pub(crate) fn compare_file(&self, baseline: u64, id: u64) -> Result<Preview, Fault> {
        let file = self
            .file
            .as_ref()
            .filter(|f| f.baseline == baseline)
            .ok_or(Fault::Changed)?;
        let (_, after) = self.read_pinned(&file.path, None, |current, total| {
            page::whole_if_changed(current, total, MAX_COMPARE_FILE, file.before.as_bytes())
        })?;
        let text = match after {
            Some(after) => diff::render_file(&file.before, &after)?,
            None => String::new(),
        };
        Ok(Preview {
            path: file.path.clone(),
            offset: 0,
            total: text.len() as u64,
            cursor: id,
            text,
        })
    }

    pub(crate) fn release_file(&mut self, baseline: u64) -> Result<(), Fault> {
        if self.file.as_ref().is_none_or(|f| f.baseline != baseline) {
            return Err(Fault::Changed);
        }
        self.file = None;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::project::MAX_TEXT;
    use std::fs;

    fn preview(reply: Preview) -> (String, u64, u64, String) {
        let Preview {
            path,
            offset,
            total,
            cursor,
            text,
        } = reply;
        assert_eq!(offset, 0);
        assert_eq!(total, text.len() as u64);
        (path, total, cursor, text)
    }

    #[test]
    fn baseline_is_exclusive_bounded_and_kept_until_released() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let line = "가".repeat(30) + "\r\n";
        let before = line.repeat(2000);
        assert!(before.len() > MAX_TEXT);
        let target = root.join("한글.txt");
        fs::write(&target, &before).unwrap();
        let mut project = Project::open(root.to_str().unwrap()).unwrap();
        let path = "한글.txt";
        let baseline = project.baseline_file(path, 3).unwrap();
        assert_eq!(project.baseline_file(path, 4).unwrap_err(), Fault::Busy);
        assert_eq!(project.compare_file(4, 7).unwrap_err(), Fault::Changed);
        let unchanged = preview(project.compare_file(baseline, 8).unwrap());
        assert_eq!(unchanged, (path.into(), 0, 8, String::new()));

        let after = before.replacen("가\r\n", "끝\n", 1);
        fs::write(&target, &after).unwrap();
        let (shown, _, cursor, text) = preview(project.compare_file(3, 9).unwrap());
        let context = format!(" {line}").repeat(3);
        let changed = "가".repeat(29);
        assert_eq!((shown.as_str(), cursor), ("한글.txt", 9));
        assert_eq!(
            text,
            format!("--- before\n+++ after\n@@ -1,4 +1,4 @@\n-{line}+{changed}끝\n{context}")
        );

        // A same-size change is read once past its first differing chunk.
        let same = before.replacen("가\r\n", "각\r\n", 1);
        assert_eq!(same.len(), before.len());
        fs::write(&target, &same).unwrap();
        assert_eq!(
            preview(project.compare_file(3, 9).unwrap()).3,
            format!("--- before\n+++ after\n@@ -1,4 +1,4 @@\n-{line}+{changed}각\r\n{context}")
        );

        // A comparison fault keeps the baseline for another attempt.
        fs::write(&target, "\n".repeat(8193)).unwrap();
        assert_eq!(project.compare_file(3, 10).unwrap_err(), Fault::TooLarge);
        fs::remove_file(&target).unwrap();
        assert_eq!(project.compare_file(3, 11).unwrap_err(), Fault::Missing);
        fs::write(&target, &before).unwrap();
        assert_eq!(preview(project.compare_file(3, 12).unwrap()).3, "");

        assert_eq!(project.release_file(4).unwrap_err(), Fault::Changed);
        project.release_file(3).unwrap();
        assert_eq!(project.compare_file(3, 13).unwrap_err(), Fault::Changed);
        assert_eq!(project.release_file(3).unwrap_err(), Fault::Changed);
    }

    #[test]
    fn capture_rejects_oversized_or_overlong_files_without_a_baseline() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        fs::write(root.join("lines"), "\r\n".repeat(8193)).unwrap();
        // 7000 lines of 301 B: within the line cap, past the byte bound.
        fs::write(root.join("bytes"), ("a".repeat(300) + "\n").repeat(7000)).unwrap();
        fs::write(root.join("nul"), b"a\0\n").unwrap();
        let mut project = Project::open(root.to_str().unwrap()).unwrap();
        for (path, fault) in [
            ("lines", Fault::TooLarge),
            ("bytes", Fault::TooLarge),
            ("nul", Fault::NotText),
            ("missing", Fault::Missing),
            ("../escape", Fault::InvalidPath),
        ] {
            assert_eq!(project.baseline_file(path, 1).unwrap_err(), fault, "{path}");
            assert!(project.file.is_none());
        }
        assert_eq!(project.release_file(1).unwrap_err(), Fault::Changed);
    }
}
