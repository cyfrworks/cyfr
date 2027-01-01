// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: the program that runs, and the one that lies in its place by now. The
//! system installs a newer one under an app that goes on without a window, and the
//! next start would bring that older one back.

use std::fs;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;

use tauri::AppHandle;

/// Where the program lay as it started. The system says of one that was replaced
/// that it is gone.
static LAY_AT: OnceLock<PathBuf> = OnceLock::new();

/// The press by which its person starts the newer one.
static PRESSED: OnceLock<Option<String>> = OnceLock::new();

pub(crate) fn begin() {
    if let Ok(at) = std::env::current_exe() {
        let _ = LAY_AT.set(at);
    }
}

/// Whether another program lies there than the one that runs.
pub(crate) fn is() -> bool {
    LAY_AT
        .get()
        .is_some_and(|at| is_another(at, Path::new("/proc/self/exe")))
}

pub(crate) fn pressed(press: Option<String>) {
    // The first start is the one that it begins by.
    let _ = PRESSED.set(press);
}

/// Begins the program that lies there, as this one ends.
pub(crate) fn begins(app: &AppHandle) {
    let Some(at) = LAY_AT.get() else {
        return;
    };
    // It would hand its start to this one otherwise, and end.
    tauri_plugin_single_instance::destroy(app);
    let mut newer = Command::new(at);
    crate::press::gives(&mut newer, PRESSED.get().and_then(Option::as_deref));
    if let Err(why) = newer.spawn() {
        eprintln!("the newer program did not begin: {why}");
    }
}

/// Where nothing lies any more there is nothing to give way to.
fn is_another(there: &Path, runs: &Path) -> bool {
    let which = |path| fs::metadata(path).map(|it| (it.dev(), it.ino()));
    match (which(there), which(runs)) {
        (Ok(there), Ok(runs)) => there != runs,
        (_, _) => false,
    }
}

#[cfg(test)]
mod tests {
    use std::os::fd::AsRawFd as _;

    use super::*;

    #[test]
    fn another_lies_there_only_once_it_was_replaced() {
        let folder = std::env::temp_dir().join(format!("prism-replaced-{}", std::process::id()));
        fs::create_dir(&folder).unwrap();
        let (there, newer) = (folder.join("cyfr"), folder.join("newer"));
        fs::write(&there, "one").unwrap();
        // As the system has the one that runs, whatever lies there.
        let file = fs::File::open(&there).unwrap();
        let runs = format!("/proc/self/fd/{}", file.as_raw_fd());
        let is = || is_another(&there, Path::new(&runs));
        assert!(!is());
        fs::write(&newer, "another").unwrap();
        fs::rename(&newer, &there).unwrap();
        assert!(is());
        fs::remove_file(&there).unwrap();
        assert!(!is());
        fs::remove_dir(&folder).unwrap();
    }
}
