// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Text put on the clipboard. Nothing reads it from there.

use prism_host::Text;
use prism_host::bridge::Reply;
use prism_host::commands::{MAIN, SYSTEM};
use prism_host::realm::Asker;
use tauri::{AppHandle, Manager as _};

use super::undone;
use crate::Shell;
use crate::shell::told_of;

pub(crate) fn copy(shell: &Shell, asker: Asker, text: &Text) {
    let Text(text) = text.clone();
    let app = shell.app().clone();
    // The clipboard is the thread's that has the windows.
    let _ = shell.app().run_on_main_thread(move || {
        let came = if is_in_use(&app, asker) {
            put(&text).map(|()| Reply::Copied).map_err(|_| {
                undone(
                    "not_copied",
                    "This computer did not let that be copied. Nothing was copied.",
                )
            })
        } else {
            Err(undone(
                "not_copied",
                "Only the window you are working in can copy. Nothing was copied.",
            ))
        };
        let shell = app.state::<Shell>();
        shell.with(|homes, _| homes.replied(asker, came));
    });
}

/// Whether its person works in the very window that asked. Nobody is asked
/// before a copy, so none is made behind their back, while they are in another
/// program and may paste there.
fn is_in_use(app: &AppHandle, asker: Asker) -> bool {
    let asked = match asker {
        Asker::App { generation, .. } => {
            let main = app.get_webview_window(MAIN);
            main.filter(|main| told_of(main) == Some(generation))
        }
        Asker::Form { .. } => app.get_webview_window(SYSTEM),
    };
    asked.is_some_and(|window| window.is_focused().unwrap_or(false))
}

#[cfg(not(target_os = "linux"))]
fn put(text: &str) -> std::io::Result<()> {
    prism_platform::copy(text)
}

#[cfg(target_os = "linux")]
fn put(text: &str) -> std::io::Result<()> {
    let display = gtk::gdk::Display::default().ok_or(std::io::ErrorKind::NotConnected)?;
    let clipboard = gtk::Clipboard::default(&display).ok_or(std::io::ErrorKind::NotFound)?;
    clipboard.set_text(text);
    Ok(())
}

/// The command by which a person installs a newer release where the app does
/// not. They pressed for it on the system surface, which the host held to its
/// guard: no window is looked at here.
pub(crate) fn command(shell: &Shell, page: u64, command: &str) {
    let (app, command) = (shell.app().clone(), command.to_owned());
    // The clipboard is the thread's that has the windows.
    let _ = shell.app().run_on_main_thread(move || {
        let came = put(&command).map_err(|_| {
            undone(
                "not_copied",
                "This computer did not let that be copied. Nothing was copied.",
            )
        });
        let shell = app.state::<Shell>();
        shell.with(|homes, now| homes.command_copied(page, came, now));
    });
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    use super::*;

    /// Read back by another program, while this one goes on as a program
    /// with windows does.
    #[test]
    #[ignore = "it needs a display and xclip, and takes the place of what is on the clipboard"]
    fn what_is_copied_is_there_for_the_next_program() {
        gtk::init().unwrap();
        for text in ["one", "zwei \"Zeilen\"\nund 三 👩‍🚀 $HOME\n"] {
            put(text).unwrap();
            let mut paste = Command::new("xclip");
            paste.args(["-o", "-selection", "clipboard", "-t", "UTF8_STRING"]);
            let mut pastes = paste.stdout(Stdio::piped()).spawn().unwrap();
            let until = Instant::now() + Duration::from_secs(10);
            while pastes.try_wait().unwrap().is_none() && Instant::now() < until {
                gtk::main_iteration_do(false);
                std::thread::sleep(Duration::from_millis(1));
            }
            let pasted = pastes.wait_with_output().unwrap().stdout;
            assert_eq!(String::from_utf8(pasted).unwrap(), text);
        }
    }
}
