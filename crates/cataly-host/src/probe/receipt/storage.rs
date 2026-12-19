use std::fs::File;
#[cfg(any(target_os = "linux", feature = "macos-local"))]
use std::io::Write;
use std::io::{self, ErrorKind, Read, Seek};
use std::os::fd::OwnedFd;
use std::path::Path;
#[cfg(any(target_os = "linux", feature = "macos-local"))]
use std::path::PathBuf;

use rustix::fs::{FileType, Mode, OFlags, RawMode, Stat, fstat};
#[cfg(target_os = "linux")]
use rustix::fs::{ResolveFlags, open, openat2};
use rustix::process::geteuid;

#[cfg(target_os = "macos")]
use crate::project::darwin::{Leaf, require_materialized};
#[cfg(target_os = "linux")]
use crate::project::proc_path;
use crate::project::{open_local_dir, unchanged, valid_abs};

#[cfg(target_os = "linux")]
fn resolve() -> ResolveFlags {
    ResolveFlags::NO_XDEV
        | ResolveFlags::NO_SYMLINKS
        | ResolveFlags::NO_MAGICLINKS
        | ResolveFlags::BENEATH
}

fn owned(st: &Stat, kind: FileType, mode: RawMode) -> bool {
    FileType::from_raw_mode(st.st_mode) == kind
        && st.st_mode & 0o7777 == mode
        && st.st_uid == geteuid().as_raw()
}

fn receipt_ok(st: &Stat) -> bool {
    owned(st, FileType::RegularFile, 0o600) && st.st_nlink == 1
}

// The initial stamp has already passed receipt_ok. Compare the same private
// file attributes without looking up the effective user again on each fstat.
fn same_receipt(st: &Stat, now: &Stat) -> bool {
    #[cfg(target_os = "macos")]
    if require_materialized(now).is_err() {
        return false;
    }
    unchanged(st, now)
        && st.st_mode == now.st_mode
        && st.st_uid == now.st_uid
        && st.st_nlink == now.st_nlink
}

pub(in crate::probe) fn pin_dir(path: &str) -> io::Result<(OwnedFd, Stat)> {
    let dir = open_local_dir(path).map_err(|_| io::Error::from(ErrorKind::PermissionDenied))?;
    let st = fstat(&dir)?;
    #[cfg(target_os = "macos")]
    require_materialized(&st)?;
    if !owned(&st, FileType::Directory, 0o700) {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok((dir, st))
}

pub(in crate::probe) fn directory_file(dir: &OwnedFd, before: &Stat) -> io::Result<File> {
    let dot = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::NOFOLLOW;
    #[cfg(target_os = "linux")]
    let file = File::from(openat2(dir, ".", dot, Mode::empty(), resolve())?);
    #[cfg(target_os = "macos")]
    let file = File::from(rustix::fs::openat(dir, ".", dot, Mode::empty())?);
    let current = fstat(&file)?;
    #[cfg(target_os = "macos")]
    require_materialized(&current)?;
    if !unchanged(before, &current) {
        return Err(ErrorKind::PermissionDenied.into());
    }
    Ok(file)
}

fn pin(path: &Path) -> io::Result<(OwnedFd, Stat, &str)> {
    let full = path
        .to_str()
        .filter(|s| valid_abs(s) && !s.ends_with('/'))
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
    let (parent, name) = full
        .rsplit_once('/')
        .ok_or_else(|| io::Error::from(ErrorKind::InvalidInput))?;
    let parent = if parent.is_empty() { "/" } else { parent };
    let (dir, st) = pin_dir(parent)?;
    Ok((dir, st, name))
}

#[cfg(any(target_os = "linux", feature = "macos-local"))]
pub(in crate::probe) struct Pending {
    file: File,
    path: PathBuf,
    version: Stat,
    #[cfg(target_os = "macos")]
    parent: Stat,
}

fn check_name(path: &Path, expected: &Stat) -> io::Result<()> {
    let (dir, _, name) = pin(path)?;
    check_at(&dir, name, expected)
}

pub(in crate::probe) fn check_at(dir: &OwnedFd, name: &str, expected: &Stat) -> io::Result<()> {
    #[cfg(target_os = "linux")]
    let current = rustix::fs::statat(dir, name, rustix::fs::AtFlags::SYMLINK_NOFOLLOW)?;
    #[cfg(target_os = "macos")]
    let current = Leaf::new(dir, name)?.stat()?;
    if !receipt_ok(&current) || !unchanged(expected, &current) {
        return Err(ErrorKind::InvalidData.into());
    }
    Ok(())
}

#[cfg(any(target_os = "linux", feature = "macos-local"))]
impl Drop for Pending {
    fn drop(&mut self) {
        // flock belongs to the open file description. A concurrent worker
        // between fork and exec can still hold a CLOEXEC duplicate after
        // close. Only this writer owns the lease, so end it explicitly.
        let _ = self.file.unlock();
    }
}

#[cfg(all(target_os = "macos", feature = "macos-local"))]
fn check_created(path: &Path, file: &File, parent: &Stat, version: &Stat) -> io::Result<()> {
    require_materialized(version)?;
    let (dir, current, name) = pin(path)?;
    // Other turns can change the directory's timestamps, but cannot replace
    // its identity or make a case-insensitive alias the receipt's name.
    if !receipt_ok(version)
        || (parent.st_dev, parent.st_ino) != (current.st_dev, current.st_ino)
        || rustix::fs::getpath(file)?.as_bytes() != path.as_os_str().as_encoded_bytes()
    {
        return Err(ErrorKind::InvalidData.into());
    }
    check_at(&dir, name, version)
}

#[cfg(any(target_os = "linux", feature = "macos-local"))]
impl Pending {
    pub(in crate::probe) fn check(&self) -> io::Result<()> {
        #[cfg(target_os = "linux")]
        {
            check_name(&self.path, &self.version)
        }
        #[cfg(target_os = "macos")]
        {
            let current = fstat(&self.file)?;
            if !same_receipt(&self.version, &current) {
                return Err(ErrorKind::InvalidData.into());
            }
            check_created(&self.path, &self.file, &self.parent, &current)
        }
    }

    pub(in crate::probe) fn finish(mut self, terminal: &[u8]) -> io::Result<()> {
        self.check()?;
        self.file.write_all(terminal)?;
        #[cfg(target_os = "linux")]
        self.file.sync_all()?;
        #[cfg(target_os = "macos")]
        rustix::fs::fcntl_fullfsync(&self.file)?;
        let version = fstat(&self.file)?;
        #[cfg(target_os = "linux")]
        {
            check_name(&self.path, &version)
        }
        #[cfg(target_os = "macos")]
        {
            check_created(&self.path, &self.file, &self.parent, &version)
        }
    }
}

#[cfg(any(target_os = "linux", feature = "macos-local"))]
pub(in crate::probe) fn create(path: &Path, pending: &[u8]) -> io::Result<Pending> {
    let (dir, before, name) = pin(path)?;
    let dir_sync = directory_file(&dir, &before)?;
    let flags = OFlags::WRONLY
        | OFlags::APPEND
        | OFlags::CREATE
        | OFlags::EXCL
        | OFlags::CLOEXEC
        | OFlags::NOFOLLOW
        | OFlags::NOCTTY;
    let mode = Mode::RUSR | Mode::WUSR;
    #[cfg(target_os = "linux")]
    let file = File::from(openat2(&dir, name, flags, mode, resolve())?);
    #[cfg(target_os = "macos")]
    let file = {
        if !name
            .strip_suffix(".review")
            .is_some_and(cataly_core::valid_session)
        {
            return Err(ErrorKind::InvalidInput.into());
        }
        File::from(rustix::fs::openat(&dir, name, flags, mode)?)
    };
    file.try_lock().map_err(io::Error::from)?;
    let initial = fstat(&file)?;
    #[cfg(target_os = "linux")]
    if !receipt_ok(&initial) {
        return Err(io::Error::from(ErrorKind::PermissionDenied));
    }
    #[cfg(target_os = "macos")]
    check_created(path, &file, &before, &initial)?;
    (&file).write_all(pending)?;
    #[cfg(target_os = "linux")]
    {
        file.sync_all()?;
        dir_sync.sync_all()?;
    }
    #[cfg(target_os = "macos")]
    {
        rustix::fs::fsync(&file)?;
        rustix::fs::fcntl_fullfsync(&dir_sync)?;
    }
    let version = fstat(&file)?;
    #[cfg(target_os = "macos")]
    check_created(path, &file, &before, &version)?;
    Ok(Pending {
        file,
        path: path.to_owned(),
        version,
        #[cfg(target_os = "macos")]
        parent: before,
    })
}

#[cfg(target_os = "linux")]
#[test]
fn inherited_descriptor_does_not_extend_a_completed_or_abandoned_lease() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::Builder::new()
        .permissions(std::fs::Permissions::from_mode(0o700))
        .tempdir_in("/tmp")
        .unwrap();
    for finish in [false, true] {
        let path = dir.path().join(if finish { "done" } else { "abandoned" });
        let pending = create(&path, b"pending\n").unwrap();
        let inherited = pending.file.try_clone().unwrap();
        assert_eq!(read(&path, 32).unwrap_err().kind(), ErrorKind::WouldBlock);
        if finish {
            pending.finish(b"done\n").unwrap();
        } else {
            drop(pending);
        }
        let bytes = read(&path, 32).unwrap();
        assert_eq!(
            bytes,
            if finish {
                b"pending\ndone\n".as_slice()
            } else {
                b"pending\n".as_slice()
            }
        );
        drop(inherited);
    }
}

pub(in crate::probe) fn read(path: &Path, limit: usize) -> io::Result<Vec<u8>> {
    inspect_path(path, limit, ErrorKind::InvalidData, |input| input.bytes()).map(|(buf, _)| buf)
}

/// Recheck the approved bytes under the same lock and name checks as `read`.
#[cfg(target_os = "linux")]
pub(in crate::probe) fn matches(path: &Path, limit: usize, digest: &[u8; 32]) -> io::Result<bool> {
    inspect_path(path, limit, ErrorKind::InvalidData, |mut input| {
        input.matches(digest)
    })
    .map(|(same, _)| same)
}

/// The engine's retained output already holds the prefix. Compare it byte for
/// byte with the locked original. Check the receipt at the prefix boundary,
/// then finish the same hash for the full record.
#[cfg(target_os = "linux")]
pub(in crate::probe) fn verified_suffix<'a>(
    path: &Path,
    bytes: &'a [u8],
    digest: &[u8; 32],
) -> io::Result<(&'a [u8], [u8; 32])> {
    let mut hash = cataly_protocol::ReviewDigest::default();
    let (suffix, _) = inspect_path(path, bytes.len(), ErrorKind::InvalidData, |input| {
        let (prefix, suffix) = bytes.split_at(input.size);
        crate::project::verify_bytes(input.file, prefix).map_err(|_| ErrorKind::InvalidData)?;
        if hash.extend(prefix) != *digest {
            return Err(ErrorKind::InvalidData.into());
        }
        Ok(suffix)
    })?;
    Ok((suffix, hash.extend(suffix)))
}

/// A locked, size-checked input. Never share the descriptor with a client or
/// keep it across requests. A matching stamp is a hint, not proof of content.
pub(in crate::probe) struct Input<'a> {
    file: &'a File,
    size: usize,
    pub(in crate::probe) version: &'a Stat,
}

impl Input<'_> {
    pub(in crate::probe) fn bytes(self) -> io::Result<Vec<u8>> {
        let mut buf = Vec::with_capacity(self.size + 1);
        self.file.take(self.size as u64 + 1).read_to_end(&mut buf)?;
        if buf.len() != self.size {
            return Err(ErrorKind::InvalidData.into());
        }
        Ok(buf)
    }

    /// Revalidate a possible display-cache hit without buffering the file.
    /// A same-stamp rewrite still needs a new decode from the locked inode.
    pub(in crate::probe) fn matches(&mut self, expected: &[u8; 32]) -> io::Result<bool> {
        let cap = self.size as u64 + 1;
        let mut input = self.file.take(cap);
        let digest = cataly_protocol::bounded_digest(&mut input, cap)?;
        if input.limit() != 1 {
            return Err(ErrorKind::InvalidData.into());
        }
        if digest == *expected {
            return Ok(true);
        }
        self.file.rewind()?;
        Ok(false)
    }
}

/// Display-only sources distinguish excess input from damaged receipts.
pub(in crate::probe) fn read_input<T>(
    path: &Path,
    limit: usize,
    inspect: impl FnOnce(Input<'_>) -> io::Result<T>,
) -> io::Result<(T, Stat)> {
    inspect_path(path, limit, ErrorKind::FileTooLarge, inspect)
}

fn inspect_path<T>(
    path: &Path,
    limit: usize,
    oversized: ErrorKind,
    inspect: impl FnOnce(Input<'_>) -> io::Result<T>,
) -> io::Result<(T, Stat)> {
    let (dir, _, name) = pin(path)?;
    let (value, st) = inspect_at(&dir, name, limit, oversized, inspect)?;
    check_name(path, &st)?;
    Ok((value, st))
}

// A batch reader must recheck every name and the directory binding before
// accepting the batch. Never resolve an absolute path between entries.
pub(in crate::probe) fn read_at(
    dir: &OwnedFd,
    name: &str,
    limit: usize,
) -> io::Result<(Vec<u8>, Stat)> {
    inspect_at(dir, name, limit, ErrorKind::InvalidData, |input| {
        input.bytes()
    })
}

fn inspect_at<T>(
    dir: &OwnedFd,
    name: &str,
    limit: usize,
    oversized: ErrorKind,
    inspect: impl FnOnce(Input<'_>) -> io::Result<T>,
) -> io::Result<(T, Stat)> {
    #[cfg(target_os = "linux")]
    let node = {
        let flags = OFlags::PATH | OFlags::CLOEXEC | OFlags::NOFOLLOW;
        openat2(dir, name, flags, Mode::empty(), resolve())?
    };
    #[cfg(target_os = "linux")]
    let st = fstat(&node)?;
    #[cfg(target_os = "macos")]
    let node = Leaf::new(dir, name)?;
    #[cfg(target_os = "macos")]
    let st = node.stat()?;
    if !receipt_ok(&st) {
        return Err(io::Error::from(ErrorKind::PermissionDenied));
    }
    #[cfg(target_os = "linux")]
    let file = {
        let flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NONBLOCK | OFlags::NOCTTY;
        File::from(open(proc_path(&node), flags, Mode::empty())?)
    };
    #[cfg(target_os = "macos")]
    let file = File::from(node.open()?);
    let before = fstat(&file)?;
    if !same_receipt(&st, &before) {
        return Err(io::Error::from(ErrorKind::PermissionDenied));
    }
    file.try_lock_shared().map_err(io::Error::from)?;
    let size = usize::try_from(st.st_size).map_err(|_| ErrorKind::InvalidData)?;
    if size > limit {
        return Err(oversized.into());
    }
    let value = inspect(Input {
        file: &file,
        size,
        version: &st,
    })?;
    if !same_receipt(&st, &fstat(&file)?) {
        return Err(ErrorKind::InvalidData.into());
    }
    Ok((value, st))
}

#[cfg(target_os = "linux")]
#[test]
fn locked_source_must_match_both_the_receipt_and_the_extended_archive() {
    use cataly_protocol::review_digest;
    use std::{fs, os::unix::fs::PermissionsExt};

    let dir = tempfile::tempdir().unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let path = dir.path().join("original.jsonl");
    let mut bytes = vec![b'a'; 65_537];
    let len = bytes.len();
    let digest = review_digest(&bytes);
    let locked = create(&path, &bytes).unwrap();
    bytes.extend_from_slice(b"next");
    assert!(matches(&path, len, &digest).is_err());
    assert!(verified_suffix(&path, &bytes, &digest).is_err());
    drop(locked);
    assert!(matches(&path, len, &digest).unwrap());
    let (suffix, full_digest) = verified_suffix(&path, &bytes, &digest).unwrap();
    assert_eq!(suffix, b"next");
    assert_eq!(full_digest, review_digest(&bytes));
    assert!(verified_suffix(&path, &bytes[..len - 1], &digest).is_err());

    bytes[len - 1] = b'b';
    assert!(verified_suffix(&path, &bytes, &digest).is_err());
    fs::write(&path, &bytes[..len]).unwrap();
    assert!(!matches(&path, len, &digest).unwrap());
    assert!(verified_suffix(&path, &bytes, &digest).is_err());
}

#[cfg(all(target_os = "macos", feature = "macos-local", test))]
#[test]
fn pending_review_refuses_a_replaced_name_or_parent() {
    use std::fs;
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let name = "0b9f6c1e-3d2a-4f5b-8c7d-1e2f3a4b5c6d.review";
    for replace_parent in [false, true] {
        let dir = root.join(if replace_parent { "parent" } else { "name" });
        let create_dir = || fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        create_dir();
        let path = dir.join(name);
        let pending = create(&path, b"pending\n").unwrap();
        let original = if replace_parent {
            let removed = root.join("old-parent");
            fs::rename(&dir, &removed).unwrap();
            create_dir();
            removed.join(name)
        } else {
            let removed = dir.join("old-name");
            fs::rename(&path, &removed).unwrap();
            removed
        };
        fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .unwrap()
            .write_all(b"replacement\n")
            .unwrap();

        assert!(pending.finish(b"confirmed\n").is_err());
        assert_eq!(read(&path, 32).unwrap(), b"replacement\n");
        assert_eq!(read(&original, 32).unwrap(), b"pending\n");
    }
}

#[cfg(target_os = "macos")]
#[test]
fn batch_names_cannot_resolve_through_an_alias_or_escape_the_directory() {
    use std::fs::{self, Permissions};
    use std::os::unix::fs::{PermissionsExt, symlink};

    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::set_permissions(&root, Permissions::from_mode(0o700)).unwrap();
    let path = root.join("record");
    fs::write(&path, b"private").unwrap();
    fs::set_permissions(&path, Permissions::from_mode(0o600)).unwrap();
    symlink(".", root.join("alias")).unwrap();
    symlink("record", root.join("link")).unwrap();

    let (dir, _) = pin_dir(root.to_str().unwrap()).unwrap();
    let (data, version) = read_at(&dir, "record", 7).unwrap();
    assert_eq!(data, b"private");
    for name in ["alias/record", "link", path.to_str().unwrap()] {
        assert!(read_at(&dir, name, 7).is_err());
        assert!(check_at(&dir, name, &version).is_err());
    }
    assert!(read(&root.join("alias/record"), 7).is_err());
    fs::hard_link(&path, root.join("copy")).unwrap();
    assert!(read_at(&dir, "record", 7).is_err());
    assert!(check_at(&dir, "record", &version).is_err());
}
