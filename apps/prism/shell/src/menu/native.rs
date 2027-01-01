// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The menu at the name of the home that is shown, as a Mac and Windows draw
//! it for the framework.

use prism_host::commands::MAIN;
use prism_host::system::menu::{Choice, Offer};
use tauri::menu::{
    CheckMenuItem, ContextMenu as _, IsMenuItem, Menu, MenuItem, PredefinedMenuItem, Submenu,
};
use tauri::{AppHandle, LogicalPosition, Manager as _, Wry};

use super::{UNDER_THE_NAME, Waiting, chose, pressed_for};
use crate::presses;
use crate::shell::held;

/// What the lines of this menu are told by, each with its number after it.
const LINE: &str = "at-";

/// Has the menu come up with `offers`, where its person pressed for it, and says
/// when it is gone. The system runs a loop of its own for as
/// long as it is open, which is begun from the thread's: begun by the framework,
/// it would hold back a card until its person closes the menu.
pub fn opens(app: &AppHandle, offers: Vec<Offer>) {
    let its = app.clone();
    let _ = app.run_on_main_thread(move || {
        prism_platform::later(move || {
            if pressed_for(&its).is_some() {
                let _ = shows(&its, offers);
                // What closed it was pressed for no other.
                presses::takes();
            }
            chose(&its, None);
        });
    });
}

fn shows(app: &AppHandle, offers: Vec<Offer>) -> tauri::Result<()> {
    let Some(main) = app.get_webview_window(MAIN) else {
        return Ok(());
    };
    let mut lines: Vec<Box<dyn IsMenuItem<Wry>>> = Vec::new();
    let mut choices = Vec::new();
    for (nth, offer) in offers.into_iter().enumerate() {
        if offer.choice == Choice::Add {
            lines.push(Box::new(PredefinedMenuItem::separator(app)?));
        }
        let id = format!("{LINE}{nth}");
        // An ampersand names a key in a menu, and two of them are one.
        let label = offer.label.replace('&', "&&");
        lines.push(if offer.is_shown {
            let is_marked = true;
            Box::new(CheckMenuItem::with_id(
                app,
                id,
                label,
                true,
                is_marked,
                None::<&str>,
            )?)
        } else {
            Box::new(MenuItem::with_id(app, id, label, true, None::<&str>)?)
        });
        choices.push(offer.choice);
    }
    *held(&app.state::<Waiting>().choices) = choices;
    let lines: Vec<&dyn IsMenuItem<Wry>> = lines.iter().map(AsRef::as_ref).collect();
    let (x, y) = UNDER_THE_NAME;
    let place = LogicalPosition::new(f64::from(x), f64::from(y));
    Menu::with_items(app, &lines)?.popup_at(main.as_ref().window(), place)
}

/// What the line told by `id` leads to, where it is one of this menu's.
pub(super) fn line(app: &AppHandle, id: &str) -> Option<Choice> {
    let nth: usize = id.strip_prefix(LINE)?.parse().ok()?;
    held(&app.state::<Waiting>().choices).get(nth).cloned()
}

/// Has the program's menu, which is `head`, be called `name`.
pub(super) fn names(_: &AppHandle, head: &Submenu<Wry>, name: String) {
    let _ = head.set_text(name);
}
