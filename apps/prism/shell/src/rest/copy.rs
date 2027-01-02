// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Text put on the clipboard. Nothing reads it from there.

use prism_host::bridge::Reply;
use prism_host::commands::{MAIN, SYSTEM};
use prism_host::realm::Asker;
use prism_host::{Private, Text};
use tauri::{AppHandle, Manager as _};
#[cfg(target_os = "linux")]
use zeroize::Zeroizing;

use super::undone;
use crate::Shell;
use crate::shell::told_of;

pub(crate) fn copy(shell: &Shell, asker: Asker, text: &Text) {
    let Text(text) = text.clone();
    let app = shell.app().clone();
    // The clipboard is the thread's that has the windows.
    let _ = shell.app().run_on_main_thread(move || {
        let came = if is_in_use(&app, asker) {
            put(&text, false)
                .map(|()| Reply::Copied)
                .map_err(|_| undone("not_copied", "Couldn’t copy that."))
        } else {
            Err(undone(
                "not_copied",
                "Couldn’t copy: you were in another window.",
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

/// A secret stays on this computer, and out of what is kept of a clipboard by
/// whoever goes by what each system has for that.
#[cfg(not(target_os = "linux"))]
fn put(text: &str, is_secret: bool) -> std::io::Result<()> {
    if is_secret {
        prism_platform::copy_secret(text)
    } else {
        prism_platform::copy(text)
    }
}

/// The names by which a program asks for text. They are the toolkit's own, which has
/// no other way to say something beside it.
#[cfg(target_os = "linux")]
const AS_TEXT: [&str; 5] = [
    "UTF8_STRING",
    "text/plain;charset=utf-8",
    "TEXT",
    "STRING",
    "text/plain",
];

/// What KDE's clipboard and others know a secret by, and keep none of.
#[cfg(target_os = "linux")]
const HINT: (&str, &[u8]) = ("x-kde-passwordManagerHint", b"secret");

/// The same here. What is on the clipboard stays with this program until another's
/// takes its place, and is overwritten then.
#[cfg(target_os = "linux")]
fn put(text: &str, is_secret: bool) -> std::io::Result<()> {
    let display = gtk::gdk::Display::default().ok_or(std::io::ErrorKind::NotConnected)?;
    let clipboard = gtk::Clipboard::default(&display).ok_or(std::io::ErrorKind::NotFound)?;
    if !is_secret {
        clipboard.set_text(text);
        return Ok(());
    }
    let text = Zeroizing::new(text.to_owned());
    let (is_hint, is_text) = (0, 1);
    let named = |name, what| gtk::TargetEntry::new(name, gtk::TargetFlags::empty(), what);
    let mut targets = vec![named(HINT.0, is_hint)];
    targets.extend(AS_TEXT.map(|name| named(name, is_text)));
    let is_there = clipboard.set_with_data(&targets, move |_, asked, what| {
        if what == is_hint {
            asked.set(&asked.target(), 8, HINT.1);
        } else {
            asked.set_text(&text);
        }
    });
    let refused = || std::io::Error::other("the clipboard did not take it");
    is_there.then_some(()).ok_or_else(refused)
}

/// The command by which a person installs a newer release where the app does
/// not. They pressed for it on the system surface, which the host held to its
/// guard: no window is looked at here.
pub(crate) fn command(shell: &Shell, page: u64, command: &str) {
    let (app, command) = (shell.app().clone(), command.to_owned());
    // The clipboard is the thread's that has the windows.
    let _ = shell.app().run_on_main_thread(move || {
        let came = put(&command, false).map_err(|_| undone("not_copied", "Couldn’t copy that."));
        let shell = app.state::<Shell>();
        shell.with(|homes, now| homes.command_copied(page, came, now));
    });
}

/// The recovery code of an account that is made here, for the page of this number. They
/// pressed for it there, as for the command.
pub(crate) fn secret(shell: &Shell, page: u64, text: Private) {
    let app = shell.app().clone();
    // The clipboard is the thread's that has the windows.
    let _ = shell.app().run_on_main_thread(move || {
        let came = put(text.as_str(), true);
        let came = came.map_err(|_| undone("not_copied", "Couldn’t copy that."));
        let shell = app.state::<Shell>();
        shell.with(|homes, now| homes.code_copied(page, came, now));
    });
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    use super::*;

    /// What the clipboard has under `name`, read by another program while this one goes
    /// on as a program with windows does.
    fn pasted(name: &str) -> String {
        let mut paste = Command::new("xclip");
        paste.args(["-o", "-selection", "clipboard", "-t", name]);
        let mut pastes = paste.stdout(Stdio::piped()).spawn().unwrap();
        let until = Instant::now() + Duration::from_secs(10);
        while pastes.try_wait().unwrap().is_none() && Instant::now() < until {
            gtk::main_iteration_do(false);
            std::thread::sleep(Duration::from_millis(1));
        }
        // By some of the names the toolkit ends a line with both characters.
        let pasted = pastes.wait_with_output().unwrap().stdout;
        String::from_utf8(pasted).unwrap().replace("\r\n", "\n")
    }

    #[test]
    #[ignore = "it needs a display and xclip, and takes the place of what is on the clipboard"]
    fn what_is_copied_is_there_for_the_next_program_and_a_secret_says_that_it_is_one() {
        gtk::init().unwrap();
        for text in ["one", "zwei \"Zeilen\"\nund 三 👩‍🚀 $HOME\n"] {
            for is_secret in [false, true, false] {
                put(text, is_secret).unwrap();
                let names = pasted("TARGETS");
                assert_eq!(names.lines().any(|it| it == HINT.0), is_secret, "{names}");
                for name in &AS_TEXT[..2] {
                    assert_eq!(pasted(name), text, "{name}");
                }
                if is_secret {
                    assert_eq!(pasted(HINT.0).as_bytes(), HINT.1);
                }
            }
        }
    }
}
