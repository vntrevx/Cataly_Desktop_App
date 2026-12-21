//! Directory listings over one bounded scan of a pinned directory descriptor.
//! A legacy listing is a single scan that holds no descriptor afterwards. A
//! project holds at most one resumable stream: that descriptor read forward
//! once, never rescanned per page. Each page is bounded like a legacy listing
//! and sorted only within itself.

use super::{MAX_ENTRIES, MAX_NAME_BYTES, MAX_SCAN, Project, check_rel, fault, kind, unchanged};
#[cfg(target_os = "macos")]
use super::{changed_unless_unsupported, darwin::require_materialized};
use cataly_protocol::{Entry, Fault, Reply};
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

/// What a scan does with the rows its bounds leave out.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Bound {
    /// A legacy listing ends here. It reads one row past a full listing to
    /// tell a complete directory from a truncated one, drops the row over the
    /// name budget, and reports an unreadable row as truncation.
    Final,
    /// A resumable page stops at its bounds without reading on, parks the row
    /// over the name budget for the next page, and fails on an unreadable row.
    Resumable,
    /// Resumable, but a page of `MAX_ENTRIES` entries reads on within its raw
    /// row bound and parks the next usable row, so a page that ends the
    /// directory never promises an empty one after it.
    Lookahead,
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
    /// A row read but not returned because its page ran out of name bytes.
    pending: Option<Entry>,
}

impl Listing {
    /// Fills one page; returns whether rows may remain unread or unreturned.
    fn fill(&mut self, entries: &mut Vec<Entry>, bound: Bound) -> Result<bool, Fault> {
        let mut remaining = MAX_NAME_BYTES;
        if let Some(entry) = self.pending.take() {
            remaining -= entry.name.len();
            entries.push(entry);
        }
        let mut scanned = 0;
        loop {
            let full = entries.len() == MAX_ENTRIES || scanned == MAX_SCAN;
            let peek = full && bound == Bound::Lookahead && scanned < MAX_SCAN;
            if full && !peek && bound != Bound::Final {
                return Ok(true);
            }
            let Some(item) = self.reader.read() else {
                return Ok(false);
            };
            if full && !peek {
                return Ok(true);
            }
            scanned += 1;
            let e = match item {
                Ok(e) => e,
                Err(e) if bound != Bound::Final => return Err(fault(e)),
                Err(_) => return Ok(true),
            };
            match classify(&self.reader, &e)? {
                Row::Hidden => {}
                Row::Unsupported => self.skipped = true,
                Row::Entry(name, directory) => {
                    if peek || name.len() > remaining {
                        if bound != Bound::Final {
                            self.pending = Some(Entry {
                                name: name.to_owned(),
                                directory,
                            });
                        }
                        return Ok(true);
                    }
                    remaining -= name.len();
                    entries.push(Entry {
                        name: name.to_owned(),
                        directory,
                    });
                }
            }
        }
    }
}

fn target(dir: &str) -> &str {
    if dir.is_empty() { "." } else { dir }
}

impl Project {
    /// One sorted listing of `dir`, checked like a page and released before
    /// replying. `partial` covers skipped and unreadable rows and truncation.
    pub(crate) fn list(&mut self, dir: &str) -> Result<Reply, Fault> {
        self.selected = None;
        self.listing = None;
        let mut listing = self.start(dir)?;
        let (entries, truncated) = self.page(&mut listing, dir, Bound::Final)?;
        Ok(Reply::Listing {
            root: self.root.clone(),
            dir: dir.to_owned(),
            entries,
            partial: truncated || listing.skipped,
        })
    }

    /// Starts (`cursor: None`) or continues the project's directory stream.
    /// A mismatched cursor or directory leaves the current stream intact.
    pub(crate) fn directory_page(
        &mut self,
        dir: String,
        cursor: Option<u64>,
        id: u64,
    ) -> Result<Reply, Fault> {
        self.stream(dir, cursor, id, Bound::Resumable)
    }

    /// `directory_page` that reads past a full page to the next usable row:
    /// one scan both shows the first page and tells whether another exists.
    pub(crate) fn browse_page(
        &mut self,
        dir: String,
        cursor: Option<u64>,
        id: u64,
    ) -> Result<Reply, Fault> {
        self.stream(dir, cursor, id, Bound::Lookahead)
    }

    fn stream(
        &mut self,
        dir: String,
        cursor: Option<u64>,
        id: u64,
        bound: Bound,
    ) -> Result<Reply, Fault> {
        let Some(cursor) = cursor else {
            self.listing = None;
            let mut listing = self.start(&dir)?;
            let (entries, more) = self.page(&mut listing, &dir, bound)?;
            let skipped = listing.skipped;
            if more {
                listing.dir.clone_from(&dir);
                listing.cursor = id;
                self.listing = Some(Box::new(listing));
            }
            return Ok(self.reply(dir, entries, more.then_some(id), skipped));
        };
        let mut listing = self
            .listing
            .take_if(|l| l.cursor == cursor && l.dir == dir)
            .ok_or(Fault::Changed)?;
        self.check_listing(&listing, &dir)?;
        let (entries, more) = self.page(&mut listing, &dir, bound)?;
        let skipped = listing.skipped;
        if more {
            listing.cursor = id;
            self.listing = Some(listing);
        }
        Ok(self.reply(dir, entries, more.then_some(id), skipped))
    }

    /// Reads one page, then rechecks the directory and root.
    fn page(
        &self,
        listing: &mut Listing,
        dir: &str,
        bound: Bound,
    ) -> Result<(Vec<Entry>, bool), Fault> {
        let mut entries = Vec::new();
        let more = listing.fill(&mut entries, bound)?;
        #[cfg(target_os = "linux")]
        self.check_listing(listing, dir)?;
        #[cfg(target_os = "macos")]
        if bound == Bound::Final {
            self.check_final(listing, dir)?;
        } else {
            self.check_listing(listing, dir)?;
        }
        sort(&mut entries);
        Ok((entries, more))
    }

    fn reply(&self, dir: String, entries: Vec<Entry>, next: Option<u64>, skipped: bool) -> Reply {
        Reply::DirectoryPage {
            root: self.root.clone(),
            dir,
            entries,
            next,
            skipped,
        }
    }

    pub(crate) fn close_directory(&mut self, cursor: u64) -> Result<Reply, Fault> {
        self.listing
            .take_if(|l| l.cursor == cursor)
            .map(|_| Reply::Released)
            .ok_or(Fault::Changed)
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

    /// Darwin legacy listings keep their own recheck: a dataless or
    /// unsupported directory stays `Unsupported`, and the root is checked last.
    #[cfg(target_os = "macos")]
    fn check_final(&self, listing: &Listing, dir: &str) -> Result<(), Fault> {
        let current = self.reopen(dir).map_err(changed_unless_unsupported)?;
        let st = fs::fstat(&current).map_err(fault)?;
        require_materialized(&st).map_err(fault)?;
        if !unchanged(&listing.version, &st) {
            return Err(Fault::Changed);
        }
        self.verify()
    }
}
