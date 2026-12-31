// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: what the application's window has open beside itself, a list or a
//! menu of its page's or its own menu. It would lie over the window that asks,
//! with the page's words on it, or take the presses that are for that one.
//!
//! GTK has one widget at a time hold the grab, by which it hears what is
//! pressed anywhere, and whatever stays open until somebody closes it holds it
//! for as long. What holds none goes as another window gets the keyboard.

use std::time::Duration;

use gtk::prelude::*;
use gtk::{Menu, MenuShell, Popover, Widget, Window, WindowType, gdk, glib};

/// Closes what `application` has open, as its person would.
pub(crate) fn close(application: &impl IsA<Window>) {
    let Some(open) = gtk::grab_get_current() else {
        return;
    };
    if belongs_to(&open).as_ref() != Some(application.upcast_ref()) {
        return;
    }
    if let Some(menu) = open.downcast_ref::<MenuShell>() {
        menu.cancel();
    } else if let Some(day) = open.downcast_ref::<Popover>() {
        day.popdown();
    } else if open.is::<Window>() {
        // A page's list is WebKit's own, and goes by a press beside it. Hidden
        // instead, it would take its person two presses to open again.
        let beside = gdk::Event::new(gdk::EventType::ButtonPress);
        open.emit_by_name::<bool>("button-press-event", &[&beside]);
    }
}

/// Has `closes` called each time that something other than `asking` comes to
/// hold the grab: a list may be on its way as `asking` opens.
pub(crate) fn hears(asking: &impl IsA<Widget>, closes: impl Fn() + Clone + 'static) {
    asking.connect_grab_notify(move |_, has_it_again| {
        if !has_it_again {
            // WebKit takes no press before it has done with opening.
            glib::timeout_add_local_once(Duration::ZERO, closes.clone());
        }
    });
}

/// The window that `open` was opened from. A menu may be another one's.
fn belongs_to(open: &Widget) -> Option<Window> {
    let mut window = open.toplevel()?.downcast::<Window>().ok()?;
    while window.window_type() == WindowType::Popup {
        let menu = window.child().and_then(|its| its.downcast::<Menu>().ok());
        window = match menu.and_then(|menu| menu.attach_widget()) {
            Some(from) => from.toplevel()?.downcast::<Window>().ok()?,
            None => window.transient_for()?,
        };
    }
    Some(window)
}
