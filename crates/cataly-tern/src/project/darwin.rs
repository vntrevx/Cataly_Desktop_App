//! Darwin has neither `openat2` nor `O_PATH`. Never resolve a relative path
//! containing separators in a single `statat` or `openat` call: only the last
//! component would be protected by `SYMLINK_NOFOLLOW` or `NOFOLLOW`.

use super::{Fault, Project, check_rel, fault, kind};
use rustix::fs::{self, AtFlags, FileType, Mode, OFlags, Stat};
use rustix::io::{self, Errno};
use std::os::fd::OwnedFd;

// Apple XNU bsd/sys/stat.h; the locked libc does not export SF_DATALESS.
// Reject known placeholders at the available metadata checks. A concurrent
// eviction can still change the state between a check and an open or read.
const SF_DATALESS: u32 = 0x4000_0000;

pub(super) fn require_materialized(st: &Stat) -> io::Result<()> {
    if st.st_flags & SF_DATALESS != 0 {
        return Err(Errno::OPNOTSUPP);
    }
    Ok(())
}

fn read_flags() -> OFlags {
    OFlags::RDONLY | OFlags::NONBLOCK | OFlags::NOCTTY | OFlags::CLOEXEC
}

pub(super) fn open_root(path: &str) -> Result<OwnedFd, Fault> {
    let flags = read_flags() | OFlags::DIRECTORY | OFlags::NOFOLLOW_ANY;
    let fd = fs::open(path, flags, Mode::empty()).map_err(fault)?;
    let volume = fs::fstatfs(&fd).map_err(fault)?;
    let ty = volume.f_fstypename.map(|c| c as u8);
    // A local flag alone can also describe a user-space filesystem. Do not
    // rely on translated owner IDs on external media.
    let forbidden = libc::MNT_IGNORE_OWNERSHIP | libc::MNT_UNION;
    if volume.f_flags & (libc::MNT_LOCAL | forbidden) as u32 != libc::MNT_LOCAL as u32
        || !(ty.starts_with(b"apfs\0") || ty.starts_with(b"hfs\0"))
    {
        return Err(Fault::Unsupported);
    }
    if fs::getpath(&fd).map_err(fault)?.as_bytes() != path.as_bytes() {
        return Err(Fault::Denied);
    }
    Ok(fd)
}

fn lookup(e: Errno) -> Fault {
    if e == Errno::NOENT {
        Fault::Missing
    } else {
        fault(e)
    }
}

// Own the nested parent until open, without cloning a descriptor for
// a top-level file.
pub(super) struct Leaf<'a> {
    root: &'a OwnedFd,
    parent: Option<OwnedFd>,
    name: &'a str,
}

impl Leaf<'_> {
    fn dir(&self) -> &OwnedFd {
        self.parent.as_ref().unwrap_or(self.root)
    }

    fn stat(&self) -> io::Result<Stat> {
        let st = fs::statat(self.dir(), self.name, AtFlags::SYMLINK_NOFOLLOW)?;
        if kind(&st) == FileType::Symlink {
            return Err(Errno::LOOP);
        }
        require_materialized(&st)?;
        let root = fs::fstat(self.root)?;
        require_materialized(&root)?;
        if st.st_dev != root.st_dev {
            return Err(Errno::XDEV);
        }
        Ok(st)
    }

    // Never block on a FIFO substituted after the regular-file check.
    pub(super) fn open(self) -> io::Result<OwnedFd> {
        fs::openat(
            self.dir(),
            self.name,
            read_flags() | OFlags::NOFOLLOW,
            Mode::empty(),
        )
    }
}

impl Project {
    // Bind the kernel's spelling to the requested name even on a
    // case-insensitive volume.
    pub(super) fn check_path(&self, fd: &OwnedFd, path: &str) -> Result<(), Fault> {
        let actual = fs::getpath(fd).map_err(fault)?;
        let rel = actual
            .as_bytes()
            .strip_prefix(self.root.trim_end_matches('/').as_bytes())
            .and_then(|s| s.strip_prefix(b"/"));
        if rel != Some(path.as_bytes()) {
            return Err(Fault::Changed);
        }
        Ok(())
    }

    pub(super) fn directory(&self, path: &str) -> Result<OwnedFd, Fault> {
        let flags = read_flags() | OFlags::DIRECTORY | OFlags::NOFOLLOW;
        if path == "." {
            return fs::openat(&self.fd, ".", flags, Mode::empty()).map_err(fault);
        }
        check_rel(path)?;
        let root = fs::fstat(&self.fd).map_err(fault)?;
        require_materialized(&root).map_err(fault)?;
        let volume = fs::fstatfs(&self.fd).map_err(fault)?;
        let mut dir = None;
        for part in path.split('/') {
            let base = dir.as_ref().unwrap_or(&self.fd);
            let child = fs::openat(base, part, flags, Mode::empty()).map_err(lookup)?;
            let st = fs::fstat(&child).map_err(fault)?;
            require_materialized(&st).map_err(fault)?;
            // Also check the mount point: firmlinks may share a visible dev.
            if st.st_dev != root.st_dev
                || fs::fstatfs(&child).map_err(fault)?.f_mntonname != volume.f_mntonname
            {
                return Err(Fault::Denied);
            }
            dir = Some(child);
        }
        let dir = dir.ok_or(Fault::InvalidPath)?;
        self.check_path(&dir, path)?;
        Ok(dir)
    }

    pub(super) fn pin_file<'a>(&'a self, path: &'a str) -> Result<(Leaf<'a>, Stat), Fault> {
        let (parent, name) = match path.rsplit_once('/') {
            Some((dir, name)) => (Some(self.directory(dir)?), name),
            None => (None, path),
        };
        // The caller validated the whole relative path before pinning it.
        let leaf = Leaf {
            root: &self.fd,
            parent,
            name,
        };
        let st = leaf.stat().map_err(lookup)?;
        Ok((leaf, st))
    }
}

#[test]
fn dataless_stat_rejects_project_content_without_rejecting_other_flags() {
    let file = tempfile::tempfile_in("/private/tmp").unwrap();
    let mut st = fs::fstat(&file).unwrap();
    st.st_flags = libc::UF_NODUMP;
    assert!(require_materialized(&st).is_ok());
    st.st_flags |= 0x4000_0000;
    assert!(matches!(
        require_materialized(&st).map_err(fault),
        Err(Fault::Unsupported)
    ));
}

#[test]
fn long_unicode_names_carry_over_between_pages_without_loss() {
    let temp = tempfile::tempdir_in("/private/tmp").unwrap();
    let root = temp.path().canonicalize().unwrap();
    // Below 255 UTF-16 units per component but over the page's byte
    // budget long before the entry limit.
    let prefix = "界".repeat(251);
    let expected: Vec<_> = (0..300).map(|i| format!("{prefix}{i:03}")).collect();
    for name in &expected {
        std::fs::File::create(root.join(name)).unwrap();
    }
    let mut project = Project::open(root.to_str().unwrap()).unwrap();
    let mut names = Vec::new();
    let mut cursor = None;
    for id in 1.. {
        let page = project.browse_page("", cursor, id).unwrap();
        assert!(!page.skipped && !page.entries.is_empty());
        assert!(page.entries.len() < super::MAX_ENTRIES);
        assert!(serde_json::to_vec(&page.entries).unwrap().len() <= 192 * 1024);
        names.extend(page.entries.into_iter().map(|e| e.name));
        cursor = page.next;
        if cursor.is_none() {
            assert!(id >= 3);
            break;
        }
    }
    names.sort_unstable();
    assert_eq!(names, expected);
}
