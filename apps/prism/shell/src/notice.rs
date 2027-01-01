// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The system's own notices, and the number at the app's icon. What is told is
//! the host's to say, and none of it a page's: who wrote at a CYFR, and that
//! something is asked while its person is at another program.
//!
//! Each notice has a place, and one that comes has the place of the one before.
//! A press on it brings the app before its person and is told to the host by
//! that place. A system that shows none, or whose person wants none, is no
//! fault: nothing waits for a notice.

#[cfg(target_os = "linux")]
mod desktop;
#[cfg(windows)]
mod number;

use prism_host::realm::Calls;
use tauri::{AppHandle, Manager as _};

use crate::{Shell, windows};

/// The place of what CYFR itself asks. No home has it.
const ASKS: u64 = 0;
const TITLE: &str = "CYFR";

/// It says that something is there, and never whose or what: others may see that
/// screen.
const fn says(what: Calls) -> &'static str {
    match what {
        Calls::Card => "Waiting for your answer.",
        Calls::Word => "CYFR has something to tell you.",
        Calls::SignedOut => "You were signed out.",
    }
}

/// Hears of each press from now on. It is called once, on the thread that has
/// the windows.
pub(crate) fn begin(app: &AppHandle) {
    #[cfg(target_os = "linux")]
    desktop::begin(app);
    #[cfg(target_os = "macos")]
    {
        let app = app.clone();
        prism_platform::notices::hears(move |place| pressed(&app, place, None));
    }
    // What a program before this one gave leads nowhere.
    #[cfg(windows)]
    {
        let _ = app;
        prism_platform::notices::clears();
    }
}

/// Whether the program was started again with `link` by a press on a notice, which
/// is told then.
#[cfg(windows)]
pub(crate) fn is_pressed(app: &AppHandle, link: &str) -> bool {
    let place = prism_platform::notices::pressed(link);
    if let Some(place) = place {
        pressed(app, place, None);
    }
    place.is_some()
}

/// Gives the notice of `place`.
pub(crate) fn gives(place: u64, title: &str, says: &str) {
    #[cfg(target_os = "linux")]
    desktop::gives(place, title, says);
    #[cfg(not(target_os = "linux"))]
    prism_platform::notices::gives(place, title, says);
}

/// Takes it back, where it is there.
pub(crate) fn takes_back(place: u64) {
    #[cfg(target_os = "linux")]
    desktop::takes_back(place);
    #[cfg(not(target_os = "linux"))]
    prism_platform::notices::takes_back(place);
}

/// Tells its person what they are called for, and says where the system shows
/// none. On Linux that is heard later (`windows::is_not_told`).
pub(crate) fn asks(what: Calls) -> bool {
    gives(ASKS, TITLE, says(what));
    #[cfg(windows)]
    let may_be_told = prism_platform::notices::are_shown();
    #[cfg(not(windows))]
    let may_be_told = true;
    may_be_told
}

pub(crate) fn asks_no_more() {
    takes_back(ASKS);
}

/// Whether their person hears by a notice alone that something is asked
/// (`desktop::is_enough`).
#[cfg(target_os = "linux")]
pub(crate) fn is_enough() -> bool {
    desktop::is_enough()
}

/// Has the app's icon say `count`, and nothing where it is none. Its picture says
/// that something waits.
pub(crate) fn counts(app: &AppHandle, count: usize) {
    crate::tray::waits(app, count > 0);
    #[cfg(target_os = "linux")]
    {
        let _ = app;
        desktop::counts(count);
    }
    #[cfg(target_os = "macos")]
    let _ = app.run_on_main_thread(move || prism_platform::notices::counts(count as u64));
    #[cfg(windows)]
    number::counts(app, count);
}

/// A window of the app's was made, or went.
pub(crate) fn arranged(app: &AppHandle) {
    #[cfg(windows)]
    number::stands(app);
    #[cfg(not(windows))]
    let _ = app;
}

/// The program ends: a press on a notice would lead nowhere.
pub(crate) fn ends() {
    #[cfg(target_os = "linux")]
    desktop::ends();
    #[cfg(not(target_os = "linux"))]
    prism_platform::notices::clears();
}

/// The notice of `place` was pressed, by the desktop's token `press` where it has
/// one. The app comes before its person, and the host leads them on.
fn pressed(app: &AppHandle, place: u64, press: Option<String>) {
    windows::comes(app, press);
    if place == ASKS {
        return;
    }
    // Off the thread that the system tells of it by, and after the window came.
    let app = app.clone();
    let _ = app.clone().run_on_main_thread(move || {
        tauri::async_runtime::spawn(async move {
            app.state::<Shell>()
                .with(|homes, now| homes.told_pressed(place, now));
        });
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_asked_is_told_as_something_and_no_more() {
        for (what, text) in [
            (Calls::Card, "Waiting for your answer."),
            (Calls::Word, "CYFR has something to tell you."),
            (Calls::SignedOut, "You were signed out."),
        ] {
            assert_eq!(says(what), text);
        }
    }
}
