//! The developer-only Mac launcher verifies trusted installations at the
//! authorization boundaries. This is not a continuous filesystem watch.
use crate::probe::darwin;
use crate::project::unchanged;
use cataly_protocol::{Fault, trusted_executable};
use rustix::fs::{Stat, lstat};
use std::{
    io,
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
};
use tokio::sync::Notify;

struct Installation {
    host: Stat,
    guard: Stat,
    engine: Stat,
    module: Option<Stat>,
}

impl Installation {
    fn read(host: &Path, engine: &Path) -> io::Result<Self> {
        let guard = trusted_executable(Path::new(darwin::SANDBOX_EXEC))?;
        let module = darwin::trusted_engine(engine)?;
        Ok(Self {
            host: lstat(trusted_executable(host)?)?,
            guard: lstat(guard)?,
            engine: lstat(engine)?,
            module: module.as_deref().map(lstat).transpose()?,
        })
    }

    fn matches(&self, other: &Self) -> bool {
        unchanged(&self.host, &other.host)
            && unchanged(&self.guard, &other.guard)
            && unchanged(&self.engine, &other.engine)
            && match (&self.module, &other.module) {
                (None, None) => true,
                (Some(a), Some(b)) => unchanged(a, b),
                _ => false,
            }
    }
}

pub(super) struct Policy {
    host: PathBuf,
    engine: PathBuf,
    initial: Installation,
    invalid: AtomicBool,
    changed: Notify,
}

impl Policy {
    pub(super) fn capture(
        guard: &Path,
        engine: &Path,
        archive: Option<&Path>,
    ) -> Result<Self, Fault> {
        if guard.as_os_str() != darwin::SANDBOX_EXEC || archive.is_some() {
            return Err(Fault::Denied);
        }
        let host = darwin::host().map_err(|_| Fault::Isolation)?;
        let initial = Installation::read(&host, engine).map_err(|_| Fault::Isolation)?;
        Ok(Self {
            host,
            engine: engine.to_owned(),
            initial,
            invalid: AtomicBool::new(false),
            changed: Notify::new(),
        })
    }

    pub(super) fn verify(&self) -> Result<(), Fault> {
        if self.invalid.load(Ordering::Acquire) {
            return Err(Fault::Denied);
        }
        if !Installation::read(&self.host, &self.engine).is_ok_and(|now| self.initial.matches(&now))
        {
            self.invalid.store(true, Ordering::Release);
            self.changed.notify_waiters();
            return Err(Fault::Denied);
        }
        if self.invalid.load(Ordering::Acquire) {
            return Err(Fault::Denied);
        }
        Ok(())
    }

    pub(super) async fn revoked(&self) {
        let changed = self.changed.notified();
        if !self.invalid.load(Ordering::Acquire) {
            changed.await;
        }
    }
}

#[test]
fn replacing_a_trusted_engine_invalidates_existing_approval_permanently() {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir_in("/private/tmp").unwrap();
    fs::set_permissions(root.path(), fs::Permissions::from_mode(0o700)).unwrap();
    let engine = root.path().join("engine");
    let backup = root.path().join("old");
    fs::copy("/usr/bin/true", &engine).unwrap();
    let guard = Path::new(darwin::SANDBOX_EXEC);
    let policy = Policy::capture(guard, &engine, None).unwrap();
    policy.verify().unwrap();
    fs::rename(&engine, &backup).unwrap();
    fs::copy(&backup, &engine).unwrap();
    assert_eq!(policy.verify(), Err(Fault::Denied));
    fs::rename(&backup, &engine).unwrap();
    assert_eq!(policy.verify(), Err(Fault::Denied));
}
