// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The system's own windows for files, over the application's and one at a
//! time. The framework's plugin has them. It is begun here and never
//! registered: registered, it would put a script of its own into every
//! document.

use std::error::Error;
use std::sync::{Mutex, PoisonError};

use prism_host::commands::MAIN;
use prism_host::realm::Asker;
use prism_host::refusals::Fault;
use tauri::plugin::Plugin as _;
use tauri::{AppHandle, Manager as _, Wry};
use tauri_plugin_dialog::{DialogExt as _, FileDialogBuilder};

use crate::Shell;

/// Whoever has one of them open.
#[derive(Default)]
struct Open(Mutex<Option<Asker>>);

impl Open {
    /// Takes the one place there is. A window that belonged to an
    /// application that is gone may never say that it closed, and holds
    /// nobody back.
    fn take(&self, asker: Asker) -> bool {
        let mut open = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let is_free = open.is_none_or(|it| application(it) != application(asker));
        if is_free {
            *open = Some(asker);
        }
        is_free
    }

    fn leave(&self, asker: Asker) {
        let mut open = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        open.take_if(|it| *it == asker);
    }
}

/// The application that asked, by its generation. No form asks for a file.
const fn application(asker: Asker) -> Option<u64> {
    match asker {
        Asker::App { generation, .. } => Some(generation),
        Asker::Form { .. } => None,
    }
}

pub(super) fn begin(app: &AppHandle) -> Result<(), Box<dyn Error>> {
    app.manage(Open::default());
    tauri_plugin_dialog::init().initialize(app, Default::default())
}

/// Has `shows` show one, and then does `then` with what its person chose,
/// on a thread where that may take its time.
pub(crate) fn choose<T: 'static>(
    shell: &Shell,
    asker: Asker,
    shows: impl FnOnce(FileDialogBuilder<Wry>, Box<dyn FnOnce(T) + Send>),
    then: impl FnOnce(&Shell, T) + Send + 'static,
) {
    let app = shell.app().clone();
    if !app.state::<Open>().take(asker) {
        let refusal = Fault::QuestionOpen.rejection();
        shell.with(|homes, _| homes.replied(asker, Err(refusal)));
        return;
    }
    let mut files = app.dialog().file();
    if let Some(main) = app.get_webview_window(MAIN) {
        files = files.set_parent(&main);
    }
    shows(
        files,
        Box::new(move |chosen| {
            app.state::<Open>().leave(asker);
            then(&app.state::<Shell>(), chosen);
        }),
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_window_is_open_at_a_time() {
        let asker = |generation, id| Asker::App {
            generation,
            load: 0,
            id,
        };
        let open = Open::default();
        assert!(open.take(asker(1, 1)));
        assert!(!open.take(asker(1, 2)));
        // What did not open closes nothing.
        open.leave(asker(1, 2));
        assert!(!open.take(asker(1, 3)));
        open.leave(asker(1, 1));
        assert!(open.take(asker(1, 4)));
        // The next application is not held to what the last left open, and
        // nor does that end what is open now.
        assert!(open.take(asker(2, 1)));
        open.leave(asker(1, 4));
        assert!(!open.take(asker(2, 2)));
    }
}
