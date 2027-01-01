// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is opened in the system's own browser, and the one file that is opened
//! as the system opens any. On Linux the desktop's own way
//! is taken, which tells the browser of the press (`crate::press`). Elsewhere
//! the framework's plugin is called and never registered: registered, it would
//! put a script of its own into every document.

use std::path::{Path, PathBuf};

use prism_host::bridge::Reply;
use prism_host::links::{GUIDE, Page};
use prism_host::prima::GateRejection;
use prism_host::prima::identity::grammar::Home;
use prism_host::realm::Asker;
use tauri::{AppHandle, Manager as _};

use super::undone;
use crate::Shell;

/// Opens an address of the host's own, whose link comes back: in the system's
/// own window for one, or else in the browser.
pub(crate) fn address(shell: &Shell, address: &str) {
    if shell.opens(address) {
        return;
    }
    let (app, address) = (shell.app().clone(), address.to_owned());
    tauri::async_runtime::spawn_blocking(move || {
        if opened(&app, &address).is_err() {
            // The address says whose it is, and is for no log.
            eprintln!("no browser could be opened");
            let shell = app.state::<Shell>();
            shell.with(|homes, now| homes.not_opened(&address, now));
        }
    });
}

/// Opens a home as anybody opens it, for a person whom this app cannot show
/// it.
pub(crate) fn home(shell: &Shell, home: &Home) {
    anybodys(shell, home.as_str());
}

/// Opens the page that says how a CYFR of one's own is started.
pub(crate) fn guide(shell: &Shell) {
    anybodys(shell, GUIDE);
}

/// Opens a page that anybody may read, and that nothing comes back from.
fn anybodys(shell: &Shell, address: &str) {
    let (app, address) = (shell.app().clone(), address.to_owned());
    tauri::async_runtime::spawn_blocking(move || {
        if opened(&app, &address).is_err() {
            eprintln!("no browser could be opened");
        }
    });
}

/// Opens the list of whose everything in the package is.
pub(crate) fn licences(shell: &Shell) {
    let app = shell.app().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let list = std::env::current_exe().ok().map(|own| list(&own));
        if !list.is_some_and(|list| list.is_file() && shows(&app, &list)) {
            eprintln!("the list of licences could not be opened");
        }
    });
}

/// Where a package has that list, by where it has the program `own`.
fn list(own: &Path) -> PathBuf {
    let beside = if cfg!(target_os = "macos") {
        "../Resources"
    } else if cfg!(target_os = "linux") {
        "../share/cyfr"
    } else {
        "."
    };
    let folder = own.parent().unwrap_or(own);
    folder.join(beside).join("licences.txt")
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
            "No browser opened. Set a default browser, then try again.",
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

#[cfg(target_os = "linux")]
fn shows(app: &AppHandle, file: &Path) -> bool {
    tauri::Url::from_file_path(file).is_ok_and(|address| opens(app, address.as_str()))
}

#[cfg(not(target_os = "linux"))]
fn shows(_: &AppHandle, file: &Path) -> bool {
    tauri_plugin_opener::open_path(file, None::<&str>).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Where `package/` lays it, and each package's check looks for it.
    #[test]
    fn the_list_is_where_a_package_has_it() {
        let (own, there) = if cfg!(target_os = "macos") {
            let app = "/Applications/CYFR.app/Contents";
            (
                format!("{app}/MacOS/prism"),
                format!("{app}/MacOS/../Resources"),
            )
        } else if cfg!(target_os = "linux") {
            (
                "/usr/bin/prism".to_owned(),
                "/usr/bin/../share/cyfr".to_owned(),
            )
        } else {
            (r"C:\CYFR\prism.exe".to_owned(), r"C:\CYFR".to_owned())
        };
        assert_eq!(
            list(Path::new(&own)),
            Path::new(&there).join("licences.txt")
        );
    }
}
