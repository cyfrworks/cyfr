// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person presses in the application's window, as the shell sees it
//! itself: with the pointer's first button, with a finger, and with the keys
//! that press what has the keyboard.
//!
//! What takes the keyboard from whatever has it comes by such a press alone. A
//! page that says it was pressed may be one that somebody took over, and it may
//! say so at any time.

use std::cell::Cell;
use std::time::{Duration, Instant};

/// How long one counts, from when it began: what its page asks for it comes as
/// the button is let go of, and a slow hand holds one down for seconds.
const COUNTS: Duration = Duration::from_secs(10);

/// What the system says of one. GTK has a menu come up for that.
#[cfg(target_os = "linux")]
pub(crate) type Press = gtk::gdk::Event;
#[cfg(not(target_os = "linux"))]
pub(crate) type Press = ();

thread_local! {
    /// The last one and when it was, until something comes for it. It is the
    /// thread's that the windows are of.
    static LAST: Cell<Option<(Instant, Press)>> = const { Cell::new(None) };
}

/// The person pressed.
fn is_one(press: Press) {
    #[cfg(not(target_os = "linux"))]
    if CLOSED.get().is_some_and(|at| at.elapsed() < CLOSING) {
        return;
    }
    LAST.set(Some((Instant::now(), press)));
}

/// How long after a menu is over the press that closed it may be seen: Windows
/// hands it on to what is under the menu. Nobody presses twice that fast.
#[cfg(not(target_os = "linux"))]
const CLOSING: Duration = Duration::from_millis(200);

#[cfg(not(target_os = "linux"))]
thread_local! {
    static CLOSED: Cell<Option<Instant>> = const { Cell::new(None) };
}

/// A menu of CYFR's own is over. What was pressed in it, and what closed it,
/// counts for nothing else.
#[cfg(not(target_os = "linux"))]
pub(crate) fn closed_a_menu() {
    LAST.take();
    CLOSED.set(Some(Instant::now()));
}

#[cfg(target_os = "linux")]
thread_local! {
    /// The key that went down last, by its place, until it comes up. One that is
    /// held says again and again that it goes down, and is one press.
    static DOWN: Cell<Option<u16>> = const { Cell::new(None) };
}

/// Whether `event` is of a key that goes down and was up before. Whatever has the
/// keyboard is told of each, and says so here.
#[cfg(target_os = "linux")]
pub(crate) fn goes_down(event: &gtk::gdk::Event) -> bool {
    use gtk::gdk::EventType;
    let place = event.keycode();
    match event.event_type() {
        EventType::KeyPress => DOWN.replace(place) != place,
        EventType::KeyRelease if DOWN.get() == place => {
            DOWN.take();
            false
        }
        _ => false,
    }
}

/// What the person pressed a moment ago, where nothing came for it yet. What
/// asks is what comes for it.
pub(crate) fn takes() -> Option<Press> {
    still_counts(LAST.take())
}

fn still_counts<One>(last: Option<(Instant, One)>) -> Option<One> {
    last.filter(|(at, _)| at.elapsed() < COUNTS)
        .map(|(_, one)| one)
}

/// Sees what is pressed in `window` from now, and nothing that was before.
#[cfg(target_os = "linux")]
pub(crate) fn sees(window: &tauri::WebviewWindow) -> tauri::Result<()> {
    use gtk::gdk::EventType;
    use gtk::glib::Propagation;
    use gtk::prelude::WidgetExt as _;

    LAST.take();
    window.with_webview(|webview| {
        // WebKit has GTK hand out a key once more that a page made nothing of,
        // whenever that page is done with it: it is the same press, with the
        // time it had.
        let newest = Cell::new(None::<u32>);
        webview.inner().connect_event(move |_, event| {
            let at = event.time();
            let is_new = |before: u32| at.wrapping_sub(before).cast_signed() > 0;
            if !newest.get().is_none_or(is_new) {
                return Propagation::Proceed;
            }
            let presses = match event.event_type() {
                EventType::ButtonPress => event.button() == Some(1),
                EventType::TouchBegin => true,
                _ => goes_down(event) && PRESSING.iter().any(|it| event.keyval() == Some(**it)),
            };
            if presses {
                newest.set(Some(at));
                is_one(event.clone());
            }
            Propagation::Proceed
        });
    })
}

/// The space and the enter keys, by what GDK calls each.
#[cfg(target_os = "linux")]
const PRESSING: [gtk::gdk::keys::Key; 5] = {
    use gtk::gdk::keys::constants::{ISO_Enter, KP_Enter, KP_Space, Return, space};
    [space, KP_Space, Return, KP_Enter, ISO_Enter]
};

/// Sees what is pressed in `window` from now, and nothing that was before.
#[cfg(not(target_os = "linux"))]
pub(crate) fn sees(window: &tauri::WebviewWindow) -> tauri::Result<()> {
    extern "C" fn tells() {
        is_one(());
    }
    LAST.take();
    #[cfg(target_os = "macos")]
    let its = window.ns_window()?;
    #[cfg(windows)]
    let its = window.hwnd()?;
    Ok(prism_platform::presses(its, tells)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_press_counts_for_a_moment() {
        let now = Instant::now();
        assert_eq!(still_counts(Some((now, 7))), Some(7));
        let before = now.checked_sub(COUNTS).expect("the clock began before");
        assert_eq!(still_counts(Some((before, 7))), None);
    }
}
