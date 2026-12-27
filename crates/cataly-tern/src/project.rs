//! Read-only project browser over untrusted (T0) files.
//!
//! The root directory is pinned once by file descriptor. Linux uses `openat2`
//! and reopens regular files through `O_PATH` descriptors. Darwin walks pinned
//! directories one component at a time and rechecks the opened file by name.

mod comparison;
#[cfg(target_os = "macos")]
mod darwin;
mod diff;
mod listing;
mod page;
use std::fs::File;
#[cfg(target_os = "linux")]
use std::os::fd::AsRawFd;
use std::os::fd::OwnedFd;

#[cfg(target_os = "macos")]
use darwin::{open_root, require_materialized};
use rustix::fs::{self, FileType, Stat};
#[cfg(target_os = "linux")]
use rustix::fs::{CWD, Mode, OFlags, ResolveFlags};
use rustix::io::Errno;

pub(super) const MAX_ENTRIES: usize = 256;
pub(super) const MAX_TEXT: usize = 128 * 1024;
const MAX_COMPARE_FILE: usize = 2 * 1024 * 1024;
const MAX_PATH: usize = 4096;
const MAX_SCAN: usize = MAX_ENTRIES * 16;
// On Darwin a single name can exceed 255 bytes. Bound the combined
// names as well as the number of entries in each JSON snapshot.
const MAX_NAME_BYTES: usize = 80 * 1024;
// Local filesystems supported by this preview. Do not read device trees,
// network mounts, or FUSE handlers just because their entries look regular.
#[cfg(target_os = "linux")]
const LOCAL_FS: &[u64] = &[
    0xef53,
    0x9123_683e,
    0x5846_5342, // ext, btrfs, XFS
    0x0102_1994,
    0x794c_7630,
    0x2fc1_2fc1,
    0xf2f5_2010, // tmpfs, overlay, ZFS, f2fs
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Fault {
    Busy,
    InvalidPath,
    Denied,
    Unavailable,
    Unsupported,
    TooLarge,
    NotText,
    Changed,
    Missing,
}

#[derive(serde::Serialize, Debug)]
pub(super) struct Entry {
    pub name: String,
    pub directory: bool,
}

#[derive(Debug)]
pub(super) struct DirectoryPage {
    pub entries: Vec<Entry>,
    pub next: Option<u64>,
    pub skipped: bool,
}

#[derive(Debug)]
pub(super) struct Preview {
    pub path: String,
    pub text: String,
    pub offset: u64,
    pub total: u64,
    pub cursor: u64,
}

pub(super) struct Project {
    fd: OwnedFd,
    root: String,
    selected: Option<Selection>,
    file: Option<comparison::FileBaseline>,
    // Only an unfinished scan holds a directory descriptor.
    listing: Option<Box<listing::Listing>>,
}

// One cursor per connection, not one buffer or index per page.
struct Selection {
    path: String,
    version: Stat,
    index: u64,
    cursor: u64,
    more: bool,
}

fn fault(e: Errno) -> Fault {
    match e {
        #[cfg(target_os = "macos")]
        Errno::OPNOTSUPP => Fault::Unsupported,
        Errno::NOSYS | Errno::INVAL | Errno::TOOBIG => Fault::Unsupported,
        Errno::LOOP | Errno::XDEV | Errno::ACCESS | Errno::PERM => Fault::Denied,
        Errno::AGAIN => Fault::Changed,
        Errno::NOTDIR | Errno::NAMETOOLONG => Fault::InvalidPath,
        _ => Fault::Unavailable,
    }
}

fn bad_char(c: char) -> bool {
    c.is_control()
        || matches!(c, '\u{061C}' | '\u{200E}' | '\u{200F}' | '\u{2028}'..='\u{202E}'
            | '\u{2066}'..='\u{2069}' | '\u{FEFF}')
}

/// Validates a non-empty relative path: no empty, `.` or `..` components,
/// no control or bidi characters, bounded length.
fn check_rel(p: &str) -> Result<(), Fault> {
    let bad = |c: &str| c.is_empty() || c == "." || c == ".." || c.chars().any(bad_char);
    if p.len() > MAX_PATH || p.starts_with('/') || p.split('/').any(bad) {
        return Err(Fault::InvalidPath);
    }
    Ok(())
}

fn valid_abs(p: &str) -> bool {
    p.len() <= MAX_PATH
        && p.strip_prefix('/')
            .is_some_and(|r| r.is_empty() || check_rel(r).is_ok())
}

fn kind(st: &Stat) -> FileType {
    FileType::from_raw_mode(st.st_mode)
}

fn same(a: &Stat, b: &Stat) -> bool {
    a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

fn unchanged(a: &Stat, b: &Stat) -> bool {
    same(a, b)
        && a.st_size == b.st_size
        && a.st_mtime == b.st_mtime
        && a.st_mtime_nsec == b.st_mtime_nsec
        && a.st_ctime == b.st_ctime
        && a.st_ctime_nsec == b.st_ctime_nsec
}

#[cfg(target_os = "linux")]
fn proc_path(fd: &impl AsRawFd) -> String {
    format!("/proc/self/fd/{}", fd.as_raw_fd())
}

#[cfg(target_os = "linux")]
fn open_root(path: &str) -> Result<OwnedFd, Fault> {
    let flags = OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC;
    let resolve = ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS;
    fs::openat2(CWD, path, flags, Mode::empty(), resolve).map_err(fault)
}

#[cfg(target_os = "linux")]
fn local_filesystem(fd: &impl std::os::fd::AsFd) -> Result<bool, Fault> {
    let fs_type = fs::fstatfs(fd).map_err(fault)?.f_type as u64 & 0xFFFF_FFFF;
    Ok(LOCAL_FS.contains(&fs_type))
}

fn open_local_dir(path: &str) -> Result<OwnedFd, Fault> {
    if !valid_abs(path) {
        return Err(Fault::InvalidPath);
    }
    let fd = open_root(path)?;
    #[cfg(target_os = "linux")]
    if !local_filesystem(&fd)? {
        return Err(Fault::Unsupported);
    }
    Ok(fd)
}

impl Project {
    pub(super) fn open(path: &str) -> Result<Self, Fault> {
        let trimmed = path
            .strip_suffix('/')
            .filter(|t| !t.is_empty())
            .unwrap_or(path);
        let fd = open_local_dir(trimmed)?;
        #[cfg(target_os = "linux")]
        let root = Self::link(&fd)?;
        #[cfg(target_os = "macos")]
        let root = {
            require_materialized(&fs::fstat(&fd).map_err(fault)?).map_err(fault)?;
            trimmed.to_owned()
        };
        Ok(Self {
            fd,
            root,
            selected: None,
            file: None,
            listing: None,
        })
    }

    /// A failed first page keeps the previous selection live; any shown
    /// file replaces it, and a single-page file leaves none to turn.
    pub(super) fn preview(&mut self, path: String, id: u64) -> Result<Preview, Fault> {
        check_rel(&path)?;
        let (after, (offset, text)) =
            self.read_pinned(&path, None, |file, total| page::read(file, total, 0))?;
        let total = after.st_size as u64;
        let more = offset + (text.len() as u64) < total;
        self.selected = more.then(|| Selection {
            path: path.clone(),
            version: after,
            index: 0,
            cursor: id,
            more,
        });
        Ok(Preview {
            path,
            text,
            offset,
            total,
            cursor: id,
        })
    }

    /// A stale cursor or invalid direction never disturbs the live selection.
    pub(super) fn turn(&mut self, cursor: u64, forward: bool, id: u64) -> Result<Preview, Fault> {
        let live = self
            .selected
            .as_ref()
            .filter(|s| s.cursor == cursor)
            .ok_or(Fault::Changed)?;
        let index = if forward && live.more {
            live.index + 1
        } else if !forward && live.index > 0 {
            live.index - 1
        } else {
            return Err(Fault::InvalidPath);
        };
        // A content fault leaves the current page available. A changed
        // file or root invalidates the cursor rather than rebinding it.
        let (after, (offset, text)) =
            match self.read_pinned(&live.path, Some(&live.version), |file, total| {
                page::read(file, total, index)
            }) {
                Ok(page) => page,
                Err(Fault::Changed) => {
                    self.selected = None;
                    return Err(Fault::Changed);
                }
                Err(e) => return Err(e),
            };
        let total = after.st_size as u64;
        let selection = self.selected.as_mut().unwrap();
        selection.version = after;
        selection.index = index;
        selection.cursor = id;
        selection.more = offset + (text.len() as u64) < total;
        Ok(Preview {
            path: selection.path.clone(),
            text,
            offset,
            total,
            cursor: id,
        })
    }

    /// Runs `read` on `path` pinned beneath the root at `expected` (when
    /// given). A file or root that changed during the read reports `Changed`
    /// ahead of any fault from `read`, so content faults prove a stable file.
    fn read_pinned<T>(
        &self,
        path: &str,
        expected: Option<&Stat>,
        read: impl FnOnce(&File, u64) -> Result<T, Fault>,
    ) -> Result<(Stat, T), Fault> {
        self.verify()?;
        let (pinned, st) = self.pin_file(path).map_err(|e| {
            #[cfg(target_os = "macos")]
            if e == Fault::Unsupported {
                return e;
            }
            if expected.is_some() {
                Fault::Changed
            } else {
                e
            }
        })?;
        if expected.is_some_and(|v| !unchanged(v, &st)) {
            return Err(Fault::Changed);
        }
        if kind(&st) != FileType::RegularFile {
            return Err(Fault::Unsupported);
        }
        let total = u64::try_from(st.st_size).map_err(|_| Fault::Unsupported)?;
        #[cfg(target_os = "linux")]
        let fd = {
            let flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOCTTY | OFlags::NONBLOCK;
            fs::open(proc_path(&pinned), flags, Mode::empty()).map_err(fault)?
        };
        #[cfg(target_os = "macos")]
        let fd = pinned.open().map_err(fault)?;
        let before = fs::fstat(&fd).map_err(fault)?;
        #[cfg(target_os = "macos")]
        require_materialized(&before).map_err(fault)?;
        if !unchanged(&st, &before) || kind(&before) != FileType::RegularFile {
            return Err(Fault::Changed);
        }
        #[cfg(target_os = "macos")]
        self.check_path(&fd, path)?;
        let file = File::from(fd);
        let page = read(&file, total);
        let after = fs::fstat(&file).map_err(fault)?;
        #[cfg(target_os = "macos")]
        require_materialized(&after).map_err(fault)?;
        #[cfg(target_os = "macos")]
        let (_, current) = self.pin_file(path).map_err(changed_unless_unsupported)?;
        #[cfg(target_os = "linux")]
        let (_, current) = self.pin_file(path).map_err(|_| Fault::Changed)?;
        if !unchanged(&before, &after) || !unchanged(&after, &current) {
            return Err(Fault::Changed);
        }
        self.verify()?;
        Ok((after, page?))
    }

    #[cfg(target_os = "linux")]
    fn pin_file(&self, path: &str) -> Result<(OwnedFd, Stat), Fault> {
        let pinned = self.beneath(path, OFlags::PATH)?;
        let st = fs::fstat(&pinned).map_err(fault)?;
        Ok((pinned, st))
    }

    #[cfg(target_os = "linux")]
    fn beneath(&self, rel: &str, flags: OFlags) -> Result<OwnedFd, Fault> {
        let resolve = ResolveFlags::BENEATH
            | ResolveFlags::NO_SYMLINKS
            | ResolveFlags::NO_MAGICLINKS
            | ResolveFlags::NO_XDEV;
        let flags = flags | OFlags::CLOEXEC;
        fs::openat2(&self.fd, rel, flags, Mode::empty(), resolve).map_err(|e| {
            if e == Errno::NOENT {
                Fault::Missing
            } else {
                fault(e)
            }
        })
    }

    /// The kernel's current path for a pinned descriptor.
    #[cfg(target_os = "linux")]
    fn link(fd: &OwnedFd) -> Result<String, Fault> {
        let s = fs::readlinkat(CWD, proc_path(fd), Vec::new())
            .map_err(fault)?
            .into_string()
            .map_err(|_| Fault::Unsupported)?;
        if valid_abs(&s) {
            Ok(s)
        } else {
            Err(Fault::Changed)
        }
    }

    /// Ensures the displayed root path still names the pinned directory.
    fn verify(&self) -> Result<(), Fault> {
        Self::verify_root(&self.fd, &self.root)
    }

    fn verify_root(fd: &OwnedFd, root: &str) -> Result<(), Fault> {
        let fresh = open_root(root).map_err(|_| Fault::Changed)?;
        let pinned = fs::fstat(fd).map_err(fault)?;
        let current = fs::fstat(&fresh).map_err(fault)?;
        #[cfg(target_os = "macos")]
        {
            require_materialized(&pinned).map_err(fault)?;
            require_materialized(&current).map_err(fault)?;
        }
        if !same(&pinned, &current) {
            return Err(Fault::Changed);
        }
        #[cfg(target_os = "linux")]
        if Self::link(fd)? != root {
            return Err(Fault::Changed);
        }
        Ok(())
    }
}

#[cfg(target_os = "macos")]
fn changed_unless_unsupported(fault: Fault) -> Fault {
    if fault == Fault::Unsupported {
        fault
    } else {
        Fault::Changed
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failed_preview_keeps_the_cursor_and_a_shown_file_replaces_it() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        std::fs::write(root.join("long"), "가\n".repeat(MAX_TEXT / 2)).unwrap();
        std::fs::write(root.join("short"), "끝\n").unwrap();
        std::fs::write(root.join("nul"), b"\0").unwrap();
        let mut project = Project::open(root.to_str().unwrap()).unwrap();
        project.preview("long".into(), 1).unwrap();
        for bad in ["nul", "missing", "../escape"] {
            assert!(project.preview(bad.into(), 2).is_err());
        }
        assert!(matches!(
            project.turn(1, true, 3),
            Ok(Preview { cursor: 3, offset, .. }) if offset > 0
        ));
        assert_eq!(project.turn(1, true, 4).unwrap_err(), Fault::Changed);
        project.preview("short".into(), 4).unwrap();
        assert_eq!(project.turn(3, false, 5).unwrap_err(), Fault::Changed);
        assert_eq!(project.turn(4, true, 5).unwrap_err(), Fault::Changed);
    }
}
