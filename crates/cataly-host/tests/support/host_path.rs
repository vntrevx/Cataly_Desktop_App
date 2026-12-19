use std::{borrow::Cow, path::Path};

#[cfg(all(target_os = "macos", feature = "macos-local"))]
pub(super) fn installed_host() -> Option<std::path::PathBuf> {
    let path = std::path::PathBuf::from(std::env::var_os("CATALY_TEST_MACOS_HOST")?);
    cataly_protocol::trusted_executable(&path)
        .expect("CATALY_TEST_MACOS_HOST must name a trusted absolute executable");
    Some(path)
}

pub(super) fn test_host() -> Cow<'static, Path> {
    #[cfg(all(target_os = "macos", feature = "macos-local"))]
    if let Some(path) = installed_host() {
        return Cow::Owned(path);
    }
    Cow::Borrowed(Path::new(env!("CARGO_BIN_EXE_cataly-host")))
}
