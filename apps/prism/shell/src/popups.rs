// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: what the application's window has open beside itself, a list or a
//! menu of its page's or its own menu. It would lie over the window that asks,
//! with the page's words on it, or take the presses that are for that one.

use std::cell::Cell;
use std::time::Duration;

use gtk::prelude::*;
use gtk::{Menu, Popover, Widget, Window, WindowType, gdk, glib};

/// GTK tells nobody that a window came, and a page may have WebKit open one
/// while its window takes nothing. So it is looked for, as often as this.
const LOOKS_EVERY: Duration = Duration::from_millis(50);

/// Does `closes` again and again for as long as `asking` is there.
pub(crate) fn keeps_closed(asking: &impl IsA<Widget>, closes: impl Fn() + 'static) {
    let looks = glib::timeout_add_local(LOOKS_EVERY, move || {
        closes();
        glib::ControlFlow::Continue
    });
    let looks = Cell::new(Some(looks));
    asking.connect_destroy(move |_| {
        if let Some(looks) = looks.take() {
            looks.remove();
        }
    });
}

/// Closes whatever `application` has open, as its person would.
pub(crate) fn close(application: &impl IsA<Window>) {
    let application = application.upcast_ref();
    let windows = Window::list_toplevels().into_iter();
    for open in windows.filter_map(|window| window.downcast::<Window>().ok()) {
        if open.window_type() != WindowType::Popup
            || !open.is_visible()
            || belongs_to(&open).as_ref() != Some(application)
        {
            continue;
        }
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
    // A day is chosen in a part of the window, which has the presses of all.
    let day = gtk::grab_get_current().and_then(|it| it.downcast::<Popover>().ok());
    if let Some(day) = day.filter(|day| day.toplevel().as_ref() == Some(application.upcast_ref())) {
        day.popdown();
    }
}

/// The window that `open` was opened from. A menu may be another one's.
fn belongs_to(open: &Window) -> Option<Window> {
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
