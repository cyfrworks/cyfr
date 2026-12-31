// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What of the host's acts is neither a window's, a home's traffic nor a
//! prompt: a file for each kind.

pub(crate) mod account;
pub(crate) mod copy;
pub(crate) mod dialog;
pub(crate) mod grants;
pub(crate) mod homes;
pub(crate) mod open;
pub(crate) mod pick;
pub(crate) mod save;

use std::error::Error;

use prism_host::prima::{Class, GateRejection, Reason, Refusal, Stage};
use tauri::{AppHandle, Manager as _};

/// What of them there is one of, before anything is asked.
pub(crate) fn begin(app: &AppHandle) -> Result<(), Box<dyn Error>> {
    app.manage(save::Said::default());
    dialog::begin(app)
}

/// What this app, or the computer it runs on, did not do.
fn undone(reason: &'static str, message: &'static str) -> GateRejection {
    let refusal = Refusal::new(Class::Unavailable, Reason::new(reason), message);
    refusal.at(Stage::Surface).into()
}

/// The answer to a page whose submission nothing here carries out.
fn unavailable() -> GateRejection {
    undone(
        "not_in_this_app",
        "This app cannot do that. Nothing was changed.",
    )
}

#[cfg(test)]
mod testing {
    use std::path::PathBuf;

    /// A folder of its own for one test, gone with it.
    pub(super) struct Folder(pub(super) PathBuf);

    impl Folder {
        pub(super) fn new(name: &str) -> Self {
            let name = format!("cyfr-{name}-{}", std::process::id());
            let folder = std::env::temp_dir().join(name);
            std::fs::create_dir_all(&folder).unwrap();
            Self(folder)
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
}
