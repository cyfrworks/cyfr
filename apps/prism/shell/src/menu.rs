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
//! comes up under the name, and goes as anything of the host's own comes. It has
//! the keyboard and the pointer of all there is on the screen while it is open,
//! so it opens for what its person pressed, and for no word of a page.

use std::sync::Mutex;

use prism_host::commands::MAIN;
use prism_host::system::menu::{Choice, Entry, Waits};
use tauri::menu::{
    CheckMenuItem, IsMenuItem, Menu, MenuEvent, MenuItem, PredefinedMenuItem, Submenu,
};
use tauri::{AppHandle, Manager as _, Wry};

#[cfg_attr(target_os = "linux", path = "menu/gtk.rs")]
#[cfg_attr(not(target_os = "linux"), path = "menu/native.rs")]
pub mod at;

use crate::presses::{self, Press};
use crate::shell::held;
use crate::{Shell, windows};

const QUIT: &str = "quit";

/// Where the menu at the name has its corner, from that of the page: under the
/// name, which stands at the top of the application's strip in every window. It
/// is in the page's own pixels, which are larger where its person reads large.
const UNDER_THE_NAME: (i32, i32) = (8, 50);

/// The press that the menu at the name may come up for: of a person who is at
/// the application, and pressed there a moment ago. The next one takes another.
fn pressed_for(app: &AppHandle) -> Option<Press> {
    let took = presses::takes();
    windows::trace(&format!(
        "asked for the menu: pressed {}, is at {}",
        took.is_some(),
        windows::is_at(app, MAIN)
    ));
    took.filter(|_| windows::is_at(app, MAIN))
}

/// What comes in the menu's place where no press was seen for it: the list of the
/// homes, in CYFR's own window, which keeps nothing from any other program. So
/// whoever presses by a screen reader or by their voice comes there too, and a page
/// that asks by itself has no more by it than by any form it may ask for.
fn instead(app: &AppHandle) -> Option<Choice> {
    windows::trace(&format!(
        "instead: is at {}, lately {}",
        windows::is_at(app, MAIN),
        presses::was_one_lately()
    ));
    (windows::is_at(app, MAIN) && !presses::was_one_lately()).then_some(Choice::All)
}

/// The person chose a line of the menu at the name, or it is gone.
fn chose(app: &AppHandle, choice: Option<Choice>) {
    if let Some(shell) = app.try_state::<Shell>() {
        shell.with(|homes, now| homes.chose(choice, now));
    }
}

/// What waits, as the menu says it, and the menu there is now.
#[derive(Default)]
pub struct Waiting {
    waits: Mutex<Waits>,
    made: Mutex<Option<Made>>,
    /// What the lines of the menu at the name lead to, in their order.
    #[cfg(not(target_os = "linux"))]
    choices: Mutex<Vec<Choice>>,
}

/// The menu by what it is called, and its entries: each that says what it leads
/// to, and the one that has a tick.
#[derive(Clone)]
struct Made {
    head: Submenu<Wry>,
    entries: [(Entry, MenuItem<Wry>); 6],
    tick: CheckMenuItem<Wry>,
}

/// Whether its person wants to be told of what is new.
pub(crate) fn tells(app: &AppHandle) -> bool {
    held(&app.state::<Waiting>().waits).is_told
}

/// Makes the menu. The one made last says what waits.
pub(crate) fn bar(app: &AppHandle) -> tauri::Result<Menu<Wry>> {
    let waiting = app.state::<Waiting>();
    let waits = held(&waiting.waits).clone();
    let made = |entry: Entry| {
        let (label, live) = (entry.label(&waits), entry.is_live(&waits));
        let item = MenuItem::with_id(app, entry.id(), label, live, None::<&str>)?;
        tauri::Result::Ok((entry, item))
    };
    let entries = [
        made(Entry::Security)?,
        made(Entry::Homes)?,
        made(Entry::Cards)?,
        made(Entry::Update)?,
        made(Entry::SignOut)?,
        made(Entry::Licences)?,
    ];
    let (id, label) = (Entry::Tells.id(), Entry::Tells.label(&waits));
    let tick = CheckMenuItem::with_id(app, id, label, true, waits.is_told, None::<&str>)?;
    let (above, below) = (
        PredefinedMenuItem::separator(app)?,
        PredefinedMenuItem::separator(app)?,
    );
    let quit = MenuItem::with_id(app, QUIT, "Quit CYFR", true, Some("CmdOrCtrl+Q"))?;
    let [security, homes, cards, update, sign_out, licences] = entries.each_ref().map(|(_, it)| it);
    let own: [&dyn IsMenuItem<Wry>; 10] = [
        security, homes, cards, update, &tick, &above, sign_out, &below, licences, &quit,
    ];
    // A Mac calls it by the program's own name, whatever it is called here.
    let head = Submenu::with_items(app, waits.head(), true, &own)?;
    let menu = Menu::with_items(app, &[&head])?;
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
    *held(&waiting.made) = Some(Made {
        head,
        entries,
        tick,
    });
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
        None if event.id().as_ref() == QUIT => drop(shell.quits()),
        None => {}
    }
}

/// Says in the menu what waits, where that is another than it says.
pub(crate) fn says(app: &AppHandle, waits: Waits) {
    let waiting = app.state::<Waiting>();
    let before = std::mem::replace(&mut *held(&waiting.waits), waits.clone());
    if before == waits {
        return;
    }
    // It is changed by the thread the windows are of, which may be making a
    // menu meanwhile: that is not waited for with this one held.
    let made = held(&waiting.made).clone();
    let Some(Made {
        head,
        entries,
        tick,
    }) = made
    else {
        return;
    };
    if before.head() != waits.head() {
        at::names(app, &head, waits.head());
    }
    // A press on it ticks it by itself, whatever came of that.
    let _ = tick.set_checked(waits.is_told);
    for (entry, its) in entries {
        if entry.label(&before) != entry.label(&waits) {
            let _ = its.set_text(entry.label(&waits));
            let _ = its.set_enabled(entry.is_live(&waits));
        }
    }
}
