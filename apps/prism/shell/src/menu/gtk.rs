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
use gtk::{
    CheckMenuItem, Container, Label, Menu, MenuBar, MenuItem, SeparatorMenuItem, Widget, gdk,
};
use prism_host::commands::MAIN;
use prism_host::system::menu::{Choice, Offer};
use tauri::menu::Submenu;
use tauri::{AppHandle, Manager as _, Wry};

use super::{UNDER_THE_NAME, chose, pressed_for};
use crate::presses::{self, Press};
use crate::windows;

thread_local! {
    /// The menu that is open, and whether it has no more to say as it goes. It
    /// is the thread's that the windows are of.
    static OPEN: RefCell<Option<(Menu, Rc<Cell<bool>>)>> = const { RefCell::new(None) };
}

/// Has the menu come up with `offers`, in the place of one that is open, where
/// its person pressed for it. Where it does not come up, it is gone at once.
pub fn opens(app: &AppHandle, offers: Vec<Offer>) {
    let its = app.clone();
    let _ = app.run_on_main_thread(move || {
        let comes = pressed_for(&its).and_then(|press| shows(&its, offers, &press));
        if comes.is_none() {
            chose(&its, None);
        }
    });
}

fn shows(app: &AppHandle, offers: Vec<Offer>, press: &Press) -> Option<()> {
    let main = app.get_webview_window(MAIN)?;
    let window = main.gtk_window().ok()?;
    // The page stands last in the window, under its title and its menu, and
    // within the shadow that a desktop has the window draw by itself.
    let page = main.default_vbox().ok()?.children().pop()?;
    // The engine draws the whole page as large as the desktop has its letters.
    let letters = WidgetExt::screen(&window)?.resolution();
    let large = if letters > 0.0 { letters / 96.0 } else { 1.0 };
    let (x, y) = UNDER_THE_NAME;
    let [x, y] = [x, y].map(|it| (f64::from(it) * large).round() as i32);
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
    // It has the keyboard, and with it the end of the press that it came for.
    menu.connect_event(|_, event| {
        presses::goes_down(event);
        gtk::glib::Propagation::Proceed
    });
    let place = gdk::Rectangle::new(left, above, 0, 0);
    let corner = gdk::Gravity::NorthWest;
    let over = window.window()?;
    if let Some((before, is_over)) = OPEN.take() {
        is_over.set(true);
        before.popdown();
    }
    windows::has_menu(true);
    menu.popup_at_rect(&over, &place, corner, corner, Some(press));
    // GTK says nothing of one that does not come, as where another program has
    // the pointer and the keyboard for a menu of its own.
    if !menu.is_mapped() {
        windows::has_menu(false);
        return None;
    }
    OPEN.set(Some((menu, is_over)));
    Some(())
}

/// The window goes that the menu was opened from, and the menu with it. GTK lets
/// go of it without a word.
pub(crate) fn goes() {
    if let Some((menu, is_over)) = OPEN.take() {
        is_over.set(true);
        menu.popdown();
        windows::has_menu(false);
    }
}

/// Has the program's menu be called `name`. The framework gives the new name to
/// an item that has no label itself, but a box with one in it, and nothing comes
/// of that.
pub(super) fn names(app: &AppHandle, _: &Submenu<Wry>, name: String) {
    let its = app.clone();
    let _ = app.run_on_main_thread(move || {
        let bar = its
            .get_webview_window(MAIN)
            .and_then(|main| main.default_vbox().ok())
            .and_then(|window| of_kind::<MenuBar>(&window));
        let head = bar.and_then(|bar| of_kind::<MenuItem>(&bar));
        let within = head.and_then(|head| head.child()?.downcast::<gtk::Box>().ok());
        if let Some(label) = within.and_then(|within| of_kind::<Label>(&within)) {
            label.set_text(&name);
        }
    });
}

/// The first of what `within` holds that is of this kind.
fn of_kind<Kind: IsA<Widget>>(within: &impl IsA<Container>) -> Option<Kind> {
    let held = within.children().into_iter();
    held.filter_map(|it| it.downcast().ok()).next()
}
