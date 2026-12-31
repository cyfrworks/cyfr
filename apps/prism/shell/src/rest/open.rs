// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is opened in the system's own browser. The framework's plugin for it
//! is called and never registered: registered, it would put a script of its
//! own into every document.

use prism_host::bridge::Reply;
use prism_host::links::Page;
use prism_host::prima::GateRejection;
use prism_host::prima::identity::grammar::Home;
use prism_host::realm::Asker;
use tauri::Manager as _;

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
        if opened(&address).is_err() {
            // The address says whose it is, and is for no log.
            eprintln!("no browser could be opened");
            let shell = app.state::<Shell>();
            shell.with(|homes, now| homes.not_returned(now));
        }
    });
}

/// Opens a home as anybody opens it, for a person whom this app cannot show
/// it.
pub(crate) fn home(home: &Home) {
    let address = home.as_str().to_owned();
    tauri::async_runtime::spawn_blocking(move || {
        if opened(&address).is_err() {
            eprintln!("no browser could be opened");
        }
    });
}

/// Opens the page the person agreed to for `asker`.
pub(crate) fn link(shell: &Shell, asker: Asker, page: &Page) {
    let address = page.as_str().to_owned();
    shell.answer(asker, move || opened(&address));
}

/// Hands `address` to the system, and waits a moment for it to say that it
/// cannot open it.
fn opened(address: &str) -> Result<Reply, GateRejection> {
    let opened = tauri_plugin_opener::open_url(address, None::<&str>);
    opened.map(|()| Reply::Opened).map_err(|_| {
        undone(
            "not_opened",
            "This computer has no browser that opens it. Nothing was opened.",
        )
    })
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use std::os::unix::fs::PermissionsExt as _;
    use std::process::Command;

    use super::*;

    const ADDRESS: &str = "https://a.example/b?c=$(id)&d=1;e='#--help";
    const OPENS: &str = "CYFR_TEST_OPENS";

    /// Runs this very test in a process that has no launcher but `script`.
    fn runs(script: &str) -> (bool, Option<String>) {
        let folder = std::env::temp_dir().join(format!("cyfr-open-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let (launcher, told) = (folder.join("xdg-open"), folder.join("told"));
        std::fs::write(&launcher, format!("#!/bin/sh\n{script}\n")).unwrap();
        std::fs::set_permissions(&launcher, std::fs::Permissions::from_mode(0o700)).unwrap();
        let test = "rest::open::tests::a_page_reaches_the_systems_browser_as_it_is";
        let ran = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", test])
            .env(OPENS, &told)
            .env("PATH", &folder)
            .output()
            .unwrap();
        let read = std::fs::read_to_string(&told).ok();
        std::fs::remove_dir_all(&folder).unwrap();
        (ran.status.success(), read)
    }

    #[test]
    fn a_page_reaches_the_systems_browser_as_it_is() {
        if std::env::var_os(OPENS).is_some() {
            assert!(Page::parse(ADDRESS).is_some());
            assert_eq!(opened(ADDRESS).ok(), Some(Reply::Opened));
            return;
        }
        let writes = format!("printf '%s|' \"$#\" \"$@\" > \"${OPENS}\"");
        assert_eq!(runs(&writes), (true, Some(format!("1|{ADDRESS}|"))));
        // One that cannot open it is told apart from one that did.
        assert_eq!(runs("exit 3"), (false, None));
    }
}
