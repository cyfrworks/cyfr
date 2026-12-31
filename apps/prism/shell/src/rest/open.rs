// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is opened in the system's own browser. On Linux the desktop's own way
//! is taken, which tells the browser of the press (`crate::press`). Elsewhere
//! the framework's plugin is called and never registered: registered, it would
//! put a script of its own into every document.

use prism_host::bridge::Reply;
use prism_host::links::Page;
use prism_host::outside::Now;
use prism_host::prima::GateRejection;
use prism_host::realm::{Act, Asker, Homes};
use tauri::{AppHandle, Manager as _};

use super::undone;
use crate::Shell;

/// Opens an address of the host's own, whose link comes back: in the system's
/// own window for one, or else in the browser. The host is told by `closed`
/// where its person closes that window, and by `unopened` where there is no
/// browser. One that is closed in a browser is told by nobody.
pub(crate) fn address(
    shell: &Shell,
    address: &str,
    closed: impl FnOnce(&mut Homes, Now) -> Vec<Act> + Send + 'static,
    unopened: impl FnOnce(&mut Homes, Now) -> Vec<Act> + Send + 'static,
) {
    if let Some(sessions) = shell.sessions() {
        return shell.opens(sessions, address, closed);
    }
    let (app, address) = (shell.app().clone(), address.to_owned());
    tauri::async_runtime::spawn_blocking(move || {
        if opened(&app, &address).is_err() {
            // The address says whose it is, and is for no log.
            eprintln!("no browser could be opened");
            app.state::<Shell>().with(unopened);
        }
    });
}

/// Opens the page the person agreed to for `asker`.
pub(crate) fn link(shell: &Shell, asker: Asker, page: &Page) {
    let (app, address) = (shell.app().clone(), page.as_str().to_owned());
    shell.answer(asker, move || opened(&app, &address));
}

/// Hands `address` to the system, whose browser comes to the front by the
/// press that asked for it.
fn opened(app: &AppHandle, address: &str) -> Result<Reply, GateRejection> {
    let is_opened = opens(app, address);
    is_opened.then_some(Reply::Opened).ok_or_else(|| {
        undone(
            "not_opened",
            "This computer has no browser that opens it. Nothing was opened.",
        )
    })
}

#[cfg(target_os = "linux")]
fn opens(app: &AppHandle, address: &str) -> bool {
    let (tells, told) = std::sync::mpsc::channel();
    let address = address.to_owned();
    let asked = app.run_on_main_thread(move || {
        let _ = tells.send(crate::press::opens(&address));
    });
    asked.is_ok() && told.recv().unwrap_or(false)
}

/// The system lets what the program in front opens come before it.
#[cfg(not(target_os = "linux"))]
fn opens(_: &AppHandle, address: &str) -> bool {
    tauri_plugin_opener::open_url(address, None::<&str>).is_ok()
}
