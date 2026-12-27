//! One pinned stream, read forward once. Each bounded page is sorted
//! independently. Keep one lookahead row so a full directory page at EOF
//! does not offer an empty next page.

#[cfg(target_os = "macos")]
use super::darwin::require_materialized;
use super::{
    DirectoryPage, Entry, Fault, MAX_ENTRIES, MAX_NAME_BYTES, MAX_SCAN, Project, check_rel, fault,
    kind, unchanged,
};
#[cfg(target_os = "linux")]
use rustix::fs::OFlags;
use rustix::fs::{self, AtFlags, Dir, DirEntry, FileType, Stat};
use std::os::fd::OwnedFd;

enum Row<'a> {
    /// `.` and `..`.
    Hidden,
    /// An unsupported name, link, or special file.
    Unsupported,
    Entry(&'a str, bool),
}

/// Classifies one raw row of `reader`.
fn classify<'a>(reader: &Dir, e: &'a DirEntry) -> Result<Row<'a>, Fault> {
    let raw = e.file_name();
    if matches!(raw.to_bytes(), b"." | b"..") {
        return Ok(Row::Hidden);
    }
    let Some(name) = raw.to_str().ok().filter(|n| check_rel(n).is_ok()) else {
        return Ok(Row::Unsupported);
    };
    let ty = match e.file_type() {
        FileType::Unknown => {
            fs::statat(reader.fd().map_err(fault)?, raw, AtFlags::SYMLINK_NOFOLLOW)
                .map_or(FileType::Unknown, |s| kind(&s))
        }
        t => t,
    };
    Ok(match ty {
        FileType::Directory => Row::Entry(name, true),
        FileType::RegularFile => Row::Entry(name, false),
        _ => Row::Unsupported,
    })
}

fn sort(entries: &mut [Entry]) {
    // Names are unique within one directory.
    entries.sort_unstable_by(|a, b| {
        b.directory
            .cmp(&a.directory)
            .then_with(|| a.name.cmp(&b.name))
    });
}

/// Built on the stack for each new scan; boxed and parked in the project only
/// when a page stream continues, then reused in place by every later page.
pub(super) struct Listing {
    reader: Dir,
    /// Set only when parked: a one-page scan never copies its path.
    dir: String,
    /// Directory metadata when the scan started; every recheck compares it.
    version: Stat,
    cursor: u64,
    /// Sticky: once a row was skipped, every later page reports it.
    skipped: bool,
    /// The first usable row beyond a page's count or byte limit.
    pending: Option<Entry>,
}

impl Listing {
    /// Fills one page; returns whether rows may remain unread or unreturned.
    fn fill(&mut self, entries: &mut Vec<Entry>) -> Result<bool, Fault> {
        let mut remaining = MAX_NAME_BYTES;
        if let Some(entry) = self.pending.take() {
            remaining -= entry.name.len();
            entries.push(entry);
        }
        for _ in 0..MAX_SCAN {
            let Some(item) = self.reader.read() else {
                return Ok(false);
            };
            match classify(&self.reader, &item.map_err(fault)?)? {
                Row::Hidden => {}
                Row::Unsupported => self.skipped = true,
                Row::Entry(name, directory) => {
                    let entry = Entry {
                        name: name.to_owned(),
                        directory,
                    };
                    if entries.len() == MAX_ENTRIES || name.len() > remaining {
                        self.pending = Some(entry);
                        return Ok(true);
                    }
                    remaining -= name.len();
                    entries.push(entry);
                }
            }
        }
        Ok(true)
    }
}

fn target(dir: &str) -> &str {
    if dir.is_empty() { "." } else { dir }
}

impl Project {
    /// A wrong cursor or directory leaves the live scan intact. An actual
    /// failure during continuation drops the scan, never replaying a row.
    pub(crate) fn browse_page(
        &mut self,
        dir: &str,
        cursor: Option<u64>,
        id: u64,
    ) -> Result<DirectoryPage, Fault> {
        let Some(cursor) = cursor else {
            self.listing = None;
            let mut listing = self.start(dir)?;
            let page = self.page(&mut listing, dir, id)?;
            if page.next.is_some() {
                dir.clone_into(&mut listing.dir);
                self.listing = Some(Box::new(listing));
            }
            return Ok(page);
        };
        let mut listing = self
            .listing
            .take_if(|l| l.cursor == cursor && l.dir == dir)
            .ok_or(Fault::Changed)?;
        self.check_listing(&listing, dir)?;
        let page = self.page(&mut listing, dir, id)?;
        if page.next.is_some() {
            self.listing = Some(listing);
        }
        Ok(page)
    }

    fn page(&self, listing: &mut Listing, dir: &str, id: u64) -> Result<DirectoryPage, Fault> {
        let mut entries = Vec::new();
        let more = listing.fill(&mut entries)?;
        self.check_listing(listing, dir)?;
        sort(&mut entries);
        listing.cursor = id;
        Ok(DirectoryPage {
            entries,
            next: more.then_some(id),
            skipped: listing.skipped,
        })
    }

    fn start(&self, dir: &str) -> Result<Listing, Fault> {
        if !dir.is_empty() {
            check_rel(dir)?;
        }
        self.verify()?;
        #[cfg(target_os = "linux")]
        let dfd = self.beneath(
            target(dir),
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NONBLOCK,
        )?;
        #[cfg(target_os = "macos")]
        let dfd = self.directory(target(dir))?;
        let version = fs::fstat(&dfd).map_err(fault)?;
        #[cfg(target_os = "macos")]
        require_materialized(&version).map_err(fault)?;
        Ok(Listing {
            reader: Dir::new(dfd).map_err(fault)?,
            dir: String::new(),
            version,
            cursor: 0,
            skipped: false,
            pending: None,
        })
    }

    #[cfg(target_os = "linux")]
    fn reopen(&self, dir: &str) -> Result<OwnedFd, Fault> {
        self.beneath(target(dir), OFlags::PATH | OFlags::DIRECTORY)
    }

    #[cfg(target_os = "macos")]
    fn reopen(&self, dir: &str) -> Result<OwnedFd, Fault> {
        self.directory(target(dir))
    }

    /// The root path still names the pinned root, the directory path still
    /// names the scanned directory, and neither descriptor saw a change.
    fn check_listing(&self, listing: &Listing, dir: &str) -> Result<(), Fault> {
        self.verify()?;
        let fresh = self.reopen(dir).map_err(|_| Fault::Changed)?;
        let current = fs::fstat(&fresh).map_err(|_| Fault::Changed)?;
        let held = listing.reader.fd().map_err(|_| Fault::Changed)?;
        let held = fs::fstat(held).map_err(|_| Fault::Changed)?;
        if !unchanged(&listing.version, &current) || !unchanged(&listing.version, &held) {
            return Err(Fault::Changed);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;
    use std::path::Path;

    fn populate(dir: &Path, count: usize) {
        fs::create_dir_all(dir).unwrap();
        for i in 0..count {
            let path = dir.join(format!("entry-{i:04}"));
            if i % 5 == 0 {
                fs::create_dir(path).unwrap();
            } else {
                fs::File::create(path).unwrap();
            }
        }
    }

    #[test]
    fn bounded_pages_are_sorted_and_reject_stale_or_misdirected_cursors() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        populate(&root.join("sub"), 800);
        let mut project = Project::open(root.to_str().unwrap()).unwrap();
        let mut cursor = None;
        let mut names = Vec::new();
        let mut directories = 0;
        for id in 1..=4 {
            let page = project.browse_page("sub", cursor, id).unwrap();
            assert!(!page.skipped && page.entries.len() <= MAX_ENTRIES);
            assert!(page.entries.windows(2).all(|pair| {
                let (a, b) = (&pair[0], &pair[1]);
                (a.directory && !b.directory) || (a.directory == b.directory && a.name < b.name)
            }));
            for entry in page.entries {
                directories += usize::from(entry.directory);
                names.push(entry.name);
            }
            if cursor.is_some() {
                assert_eq!(
                    project.browse_page("sub", cursor, 99).unwrap_err(),
                    Fault::Changed
                );
            }
            cursor = page.next;
            if cursor.is_some() {
                assert_eq!(
                    project.browse_page("SUB", cursor, 99).unwrap_err(),
                    Fault::Changed
                );
            }
        }
        assert!(cursor.is_none());
        names.sort_unstable();
        assert_eq!(
            names,
            (0..800)
                .map(|i| format!("entry-{i:04}"))
                .collect::<Vec<_>>()
        );
        assert_eq!(directories, 160);
        #[cfg(target_os = "macos")]
        assert!(matches!(
            project.browse_page("SUB", None, 100),
            Err(Fault::Changed | Fault::Missing)
        ));
    }

    #[test]
    fn skipped_only_pages_do_not_lose_later_entries() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        // Whatever the directory order, at least one of the first two
        // scans contains only unsupported rows.
        for index in 0..2 * MAX_SCAN {
            symlink("file", root.join(index.to_string())).unwrap();
        }
        fs::write(root.join("file"), "").unwrap();
        fs::write(root.join("bidi\u{202E}name"), "").unwrap();
        let mut project = Project::open(root.to_str().unwrap()).unwrap();
        let mut cursor = None;
        let mut names = Vec::new();
        let mut empty = false;
        for id in 1..=3 {
            let page = project.browse_page("", cursor, id).unwrap();
            assert!(page.skipped);
            empty |= page.entries.is_empty() && page.next.is_some();
            names.extend(page.entries.into_iter().map(|entry| entry.name));
            cursor = page.next;
            assert_eq!(cursor.is_some(), id < 3);
        }
        assert!(empty);
        assert_eq!(names, ["file"]);
    }

    #[test]
    fn swapped_or_modified_directories_end_the_stream() {
        let temp = tempfile::tempdir().unwrap();
        let outer = temp.path().canonicalize().unwrap();
        let root = outer.join("project");
        let sub = root.join("sub");
        populate(&sub, MAX_ENTRIES + 1);
        populate(&root.join("spare"), MAX_ENTRIES + 1);
        populate(&outer.join("replacement/sub"), MAX_ENTRIES + 1);
        let mut project = Project::open(root.to_str().unwrap()).unwrap();

        let mut change = |id, replace: &dyn Fn()| {
            let cursor = project.browse_page("sub", None, id).unwrap().next.unwrap();
            replace();
            for next in [id + 1, id + 2] {
                assert_eq!(
                    project.browse_page("sub", Some(cursor), next).unwrap_err(),
                    Fault::Changed
                );
            }
        };
        change(1, &|| {
            fs::rename(&sub, root.join("old")).unwrap();
            fs::rename(root.join("spare"), &sub).unwrap();
        });
        #[cfg(target_os = "linux")]
        {
            fs::File::open(&sub)
                .unwrap()
                .set_modified(std::time::UNIX_EPOCH)
                .unwrap();
            change(4, &|| fs::write(sub.join("added"), "").unwrap());
        }
        change(7, &|| {
            fs::rename(&root, outer.join("moved")).unwrap();
            fs::rename(outer.join("replacement"), &root).unwrap();
        });
    }
}
