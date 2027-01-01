// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: what the program has open beside the window that asks, a list or a
//! menu of the application's page or the application's own menu. It would lie
//! over that window, with the page's words on it, or take the presses that are
//! for that one.

use std::cell::Cell;
use std::time::Duration;

use gtk::prelude::*;
use gtk::{Dialog, Menu, Popover, Window, WindowType, gdk, glib};

/// Has nothing open beside `asking` for as long as that is there. GTK says that
/// something came in the turn in which it does, and draws it in a later one: it
/// is off the screen by then, and closed.
pub(crate) fn keeps_closed(asking: &impl IsA<Window>) {
    let asking = asking.upcast_ref::<Window>();
    let its = asking.downgrade();
    let shown = prism_platform::shown(move || {
        let Some(asking) = its.upgrade() else {
            return;
        };
        for surface in beside(&asking).filter_map(|open| open.window()) {
            surface.hide();
        }
        // WebKit takes no press before it has done with opening, and a part of
        // a window has the presses of all only then.
        glib::timeout_add_local_once(Duration::ZERO, move || close(&asking));
    });
    let shown = Cell::new(Some(shown));
    asking.connect_destroy(move |_| drop(shown.take()));
}

/// Closes whatever is open beside `asking`, as its person would.
pub(crate) fn close(asking: &impl IsA<Window>) {
    let asking = asking.upcast_ref();
    for open in beside(asking) {
        if let Some(menu) = menu_of(&open) {
            menu.cancel();
            continue;
        }
        // A page's list goes by a press beside it. Hidden instead, it would
        // take its person two presses to open again.
        let beside = gdk::Event::new(gdk::EventType::ButtonPress);
        open.emit_by_name::<bool>("button-press-event", &[&beside]);
        // What it offers to who types, and a word on what is pointed at, do not.
        open.hide();
    }
    // A day is chosen in a part of the application's window.
    let day = gtk::grab_get_current().and_then(|it| it.downcast::<Popover>().ok());
    if let Some(day) = day.filter(|day| day.toplevel().as_ref() != Some(asking.upcast_ref())) {
        day.popdown();
    }
}

/// The popups that are open and were not opened from `asking`, nor from one of
/// the system's own dialogs, which the host has open. The engine names an owner
/// for each that it opens for a page. One that leads back to no window is an input
/// method's, which tells the display alone whose it is: on Wayland fcitx offers
/// its characters so.
fn beside(asking: &Window) -> impl Iterator<Item = Window> {
    let windows = Window::list_toplevels().into_iter();
    windows
        .filter_map(|window| window.downcast::<Window>().ok())
        .filter(|window| window.window_type() == WindowType::Popup && window.is_visible())
        .filter(move |open| {
            opened_from(open).is_some_and(|from| from != *asking && !from.is::<Dialog>())
        })
}

/// The window that `open` was opened from. A menu may be another one's.
fn opened_from(open: &Window) -> Option<Window> {
    let mut window = open.clone();
    while window.window_type() == WindowType::Popup {
        window = match menu_of(&window).and_then(|menu| menu.attach_widget()) {
            Some(from) => from.toplevel()?.downcast::<Window>().ok()?,
            None => window.transient_for()?,
        };
    }
    Some(window)
}

fn menu_of(open: &Window) -> Option<Menu> {
    open.child()?.downcast::<Menu>().ok()
}
