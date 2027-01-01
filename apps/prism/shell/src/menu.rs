// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program's menu, which is there whatever a window shows. Its entries
//! and what each does are the host's (`prism_host::system::menu`); this
//! draws them and hands a press on.
//!
//! On a Mac the menu is the program's own, and has what cuts, copies and
//! pastes too: no key does that there but by a menu that says so. On the
//! other systems it stands in the application's window, and the host's own
//! window has none.
//!
//! The menu at the name of the home that is shown is a second one (`at`). It
//! comes up under the name, and goes as anything of the host's own comes.

use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};

use prism_host::system::menu::{Choice, Entry, head};
use tauri::menu::{IsMenuItem, Menu, MenuEvent, MenuItem, PredefinedMenuItem, Submenu};
use tauri::{AppHandle, Manager as _, Wry};

#[cfg_attr(target_os = "linux", path = "menu/gtk.rs")]
#[cfg_attr(not(target_os = "linux"), path = "menu/native.rs")]
pub mod at;

use crate::Shell;
use crate::shell::held;

const QUIT: &str = "quit";

/// Where the menu at the name has its corner, from that of the page: under the
/// name, which stands at the top of the application's strip in every window.
const UNDER_THE_NAME: (i32, i32) = (8, 50);

/// The person chose a line of the menu at the name, or it is gone.
fn chose(app: &AppHandle, choice: Option<Choice>) {
    if let Some(shell) = app.try_state::<Shell>() {
        shell.with(|homes, now| homes.chose(choice, now));
    }
}

/// How many cards were set aside, as the menu says it, and the entry that
/// says so in the menu there is now.
#[derive(Default)]
pub struct Waiting {
    aside: AtomicUsize,
    entry: Mutex<Option<MenuItem<Wry>>>,
    /// How many of them are of another home, and the menu whose name says so.
    elsewhere: AtomicUsize,
    head: Mutex<Option<Submenu<Wry>>>,
    /// What the lines of the menu at the name lead to, in their order.
    #[cfg(not(target_os = "linux"))]
    choices: Mutex<Vec<Choice>>,
}

/// Makes the menu. The one made last says how many cards wait.
pub(crate) fn bar(app: &AppHandle) -> tauri::Result<Menu<Wry>> {
    let waiting = app.state::<Waiting>();
    let aside = waiting.aside.load(Ordering::Acquire);
    let made = |entry: Entry| {
        let (label, live) = (entry.label(aside), entry.is_live(aside));
        MenuItem::with_id(app, entry.id(), label, live, None::<&str>)
    };
    let [security, homes, cards, sign_out] = [
        made(Entry::Security)?,
        made(Entry::Homes)?,
        made(Entry::Cards)?,
        made(Entry::SignOut)?,
    ];
    let (above, below) = (
        PredefinedMenuItem::separator(app)?,
        PredefinedMenuItem::separator(app)?,
    );
    let quit = MenuItem::with_id(app, QUIT, "Quit CYFR", true, Some("CmdOrCtrl+Q"))?;
    let own: [&dyn IsMenuItem<Wry>; 7] =
        [&security, &homes, &cards, &above, &sign_out, &below, &quit];
    // A Mac calls it by the program's own name, whatever it is called here.
    let name = head(waiting.elsewhere.load(Ordering::Acquire));
    let its = Submenu::with_items(app, name, true, &own)?;
    let menu = Menu::with_items(app, &[&its])?;
    #[cfg(target_os = "macos")]
    menu.append(&Submenu::with_items(
        app,
        "Edit",
        true,
        &[
            &PredefinedMenuItem::undo(app, None)?,
            &PredefinedMenuItem::redo(app, None)?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::cut(app, None)?,
            &PredefinedMenuItem::copy(app, None)?,
            &PredefinedMenuItem::paste(app, None)?,
            &PredefinedMenuItem::select_all(app, None)?,
        ],
    )?)?;
    *held(&waiting.entry) = Some(cards);
    *held(&waiting.head) = Some(its);
    Ok(menu)
}

/// An entry was pressed.
pub(crate) fn pressed(app: &AppHandle, event: &MenuEvent) {
    #[cfg(not(target_os = "linux"))]
    if let Some(choice) = at::line(app, event.id().as_ref()) {
        return chose(app, Some(choice));
    }
    let shell = app.state::<Shell>();
    match Entry::of(event.id().as_ref()) {
        Some(entry) => shell.with(|homes, now| homes.pressed(entry, now)),
        None if event.id().as_ref() == QUIT => shell.quit(0),
        None => {}
    }
}

/// Says in the menu how many cards wait that were set aside, and over it how
/// many of them are of another home, where that is another number than it says.
pub(crate) fn counts(app: &AppHandle, aside: usize, elsewhere: usize) {
    let waiting = app.state::<Waiting>();
    if waiting.elsewhere.swap(elsewhere, Ordering::AcqRel) != elsewhere {
        let its = held(&waiting.head).clone();
        if let Some(its) = its {
            let _ = its.set_text(head(elsewhere));
        }
    }
    if waiting.aside.swap(aside, Ordering::AcqRel) == aside {
        return;
    }
    // The entry is changed by the thread the windows are of, which may be
    // making a menu meanwhile: it is not waited for with the entry held.
    let entry = held(&waiting.entry).clone();
    if let Some(entry) = entry {
        let _ = entry.set_text(Entry::Cards.label(aside));
        let _ = entry.set_enabled(Entry::Cards.is_live(aside));
    }
}
