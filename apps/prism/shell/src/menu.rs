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

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use prism_host::system::menu::Entry;
use tauri::menu::{
    CheckMenuItem, IsMenuItem, Menu, MenuEvent, MenuItem, PredefinedMenuItem, Submenu,
};
use tauri::{AppHandle, Manager as _, Wry};

use crate::Shell;
use crate::shell::held;

const QUIT: &str = "quit";

/// How many cards were set aside and whether its person is told of what is new,
/// as the menu says it, and the entries that say so in the menu there is now.
#[derive(Default)]
pub struct Waiting {
    aside: AtomicUsize,
    entry: Mutex<Option<MenuItem<Wry>>>,
    tells: AtomicBool,
    tick: Mutex<Option<CheckMenuItem<Wry>>>,
}

/// Whether its person wants to be told of what is new.
pub(crate) fn tells(app: &AppHandle) -> bool {
    app.state::<Waiting>().tells.load(Ordering::Acquire)
}

/// Makes the menu. The one made last says how all stands.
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
    let tick = CheckMenuItem::with_id(
        app,
        Entry::Tells.id(),
        Entry::Tells.label(aside),
        true,
        tells(app),
        None::<&str>,
    )?;
    let (above, below) = (
        PredefinedMenuItem::separator(app)?,
        PredefinedMenuItem::separator(app)?,
    );
    let quit = MenuItem::with_id(app, QUIT, "Quit CYFR", true, Some("CmdOrCtrl+Q"))?;
    let own: [&dyn IsMenuItem<Wry>; 8] = [
        &security, &homes, &cards, &tick, &above, &sign_out, &below, &quit,
    ];
    let menu = Menu::with_items(app, &[&Submenu::with_items(app, "CYFR", true, &own)?])?;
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
    *held(&waiting.tick) = Some(tick);
    Ok(menu)
}

/// An entry was pressed.
pub(crate) fn pressed(app: &AppHandle, event: &MenuEvent) {
    let shell = app.state::<Shell>();
    match Entry::of(event.id().as_ref()) {
        Some(entry) => shell.with(|homes, now| homes.pressed(entry, now)),
        None if event.id().as_ref() == QUIT => drop(shell.quits()),
        None => {}
    }
}

/// Says in the menu how many cards wait that were set aside, and whether its
/// person is told of what is new, where either is not what it says.
pub(crate) fn says(app: &AppHandle, aside: usize, tells: bool) {
    let waiting = app.state::<Waiting>();
    if waiting.tells.swap(tells, Ordering::AcqRel) != tells {
        let tick = held(&waiting.tick).clone();
        if let Some(tick) = tick {
            let _ = tick.set_checked(tells);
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
