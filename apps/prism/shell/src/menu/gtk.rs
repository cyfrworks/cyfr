// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The menu at the name of the home that is shown, as GTK draws it.
//!
//! The framework has one too, and it runs a loop of its own for as long as
//! that is open: nothing is done meanwhile that was handed to the thread of
//! the windows, and a card would wait until its person closed the menu. This
//! one is only shown, and the program goes on under it.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{CheckMenuItem, Menu, MenuItem, SeparatorMenuItem, gdk};
use prism_host::commands::MAIN;
use prism_host::system::menu::{Choice, Offer};
use tauri::{AppHandle, Manager as _};

use super::{UNDER_THE_NAME, chose};
use crate::windows;

thread_local! {
    /// The menu that is open, and whether it has no more to say as it goes. It
    /// is the thread's that the windows are of.
    static OPEN: RefCell<Option<(Menu, Rc<Cell<bool>>)>> = const { RefCell::new(None) };
}

/// Has the menu come up with `offers`, in the place of one that is open.
pub fn opens(app: &AppHandle, offers: Vec<Offer>) {
    let its = app.clone();
    let _ = app.run_on_main_thread(move || {
        if shows(&its, offers).is_none() {
            chose(&its, None);
        }
    });
}

fn shows(app: &AppHandle, offers: Vec<Offer>) -> Option<()> {
    let main = app.get_webview_window(MAIN)?;
    let window = main.gtk_window().ok()?;
    // The page stands last in the window, under its title and its menu, and
    // within the shadow that a desktop has the window draw by itself.
    let page = main.default_vbox().ok()?.children().pop()?;
    let (x, y) = UNDER_THE_NAME;
    let (left, above) = page.translate_coordinates(&window, x, y)?;
    let menu = Menu::new();
    let is_over = Rc::new(Cell::new(false));
    for Offer {
        choice,
        label,
        is_shown,
    } in offers
    {
        if choice == Choice::Add {
            menu.append(&SeparatorMenuItem::new());
        }
        let line: MenuItem = if is_shown {
            let line = CheckMenuItem::with_label(&label);
            line.set_active(true);
            line.upcast()
        } else {
            MenuItem::with_label(&label)
        };
        let (its, over) = (app.clone(), Rc::clone(&is_over));
        line.connect_activate(move |_| {
            over.set(true);
            windows::has_menu(false);
            chose(&its, Some(choice.clone()));
        });
        menu.append(&line);
    }
    menu.set_attach_widget(Some(&window));
    menu.show_all();
    // It goes before it says what was chosen of it.
    let (its, over) = (app.clone(), Rc::clone(&is_over));
    menu.connect_deactivate(move |_| {
        let (its, over) = (its.clone(), Rc::clone(&over));
        gtk::glib::idle_add_local_once(move || {
            if !over.get() {
                windows::left_menu(&its);
                chose(&its, None);
            }
        });
    });
    let place = gdk::Rectangle::new(left, above, 0, 0);
    let corner = gdk::Gravity::NorthWest;
    let over = window.window()?;
    takes_down();
    windows::has_menu(true);
    menu.popup_at_rect(&over, &place, corner, corner, None);
    OPEN.set(Some((menu, is_over)));
    Some(())
}

/// Takes the menu down that is open, where one is, and says nothing of it.
fn takes_down() -> bool {
    let Some((menu, is_over)) = OPEN.take() else {
        return false;
    };
    is_over.set(true);
    windows::has_menu(false);
    menu.popdown();
    true
}

/// Something of the host's own comes: the menu goes, and nothing is chosen of
/// it.
pub(crate) fn closes(app: &AppHandle) {
    if takes_down() {
        chose(app, None);
    }
}
