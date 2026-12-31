// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The system's own windows, over the application's: those for files, of which
//! the host has one open at a time, and one that says what no page can. The
//! framework's plugin has them. It is begun here and never registered:
//! registered, it would put a script of its own into every document.

use std::error::Error;

use prism_host::bridge::Reply;
use prism_host::commands::MAIN;
use prism_host::realm::Asker;
use tauri::plugin::Plugin as _;
use tauri::{AppHandle, Manager as _, Wry};
use tauri_plugin_dialog::{DialogExt as _, FileDialogBuilder, MessageDialogKind};

use crate::shell::told_of;
use crate::{Shell, windows};

pub(super) fn begin(app: &AppHandle) -> Result<(), Box<dyn Error>> {
    tauri_plugin_dialog::init().initialize(app, Default::default())
}

/// Has `shows` show one over the window of the application that asked, and
/// then does `then` with what its person chose, on a thread where that may
/// take its time.
pub(crate) fn choose<T: 'static>(
    shell: &Shell,
    asker: Asker,
    shows: impl FnOnce(FileDialogBuilder<Wry>, Box<dyn FnOnce(T) + Send>) + Send + 'static,
    then: impl FnOnce(&Shell, T) + Send + 'static,
) {
    let app = shell.app().clone();
    // The thread that makes and destroys the windows: the one it is shown
    // over is there until it is.
    let shown = shell.app().run_on_main_thread(move || {
        let main = app.get_webview_window(MAIN);
        let Some(main) = main.filter(|main| told_of(main).is_some_and(|of| asker.is_of(of))) else {
            return over(&app.state::<Shell>(), asker);
        };
        shows(
            app.dialog().file().set_parent(&main),
            Box::new(move |chosen| {
                let shell = app.state::<Shell>();
                shell.with(|homes, _| homes.chosen(asker));
                // On some systems the application's window takes presses again
                // as this one closes, whatever the host asks by now.
                let arranged = app.clone();
                let _ = app.run_on_main_thread(move || windows::arrange(&arranged));
                then(&shell, chosen);
            }),
        );
    });
    if shown.is_err() {
        over(shell, asker);
    }
}

/// Says `what`, and does `then` once its person has closed that.
pub(crate) fn says(app: &AppHandle, what: &str, then: impl FnOnce(&Shell) + Send + 'static) {
    eprintln!("{what}");
    let message = app.dialog().message(what).title("CYFR");
    let message = message.kind(MessageDialogKind::Error);
    let message = match app.get_webview_window(MAIN) {
        Some(main) => message.parent(&main),
        None => message,
    };
    let app = app.clone();
    message.show(move |_| then(&app.state::<Shell>()));
}

/// None was shown.
fn over(shell: &Shell, asker: Asker) {
    shell.with(|homes, _| homes.chosen(asker));
    shell.with(|homes, _| homes.replied(asker, Ok(Reply::Cancelled)));
}
