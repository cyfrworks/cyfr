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
    /// When the last one was, in the page or in a menu of CYFR's, whatever it
    /// counted for.
    static SEEN: Cell<Option<Instant>> = const { Cell::new(None) };
}

/// The person pressed.
fn is_one(press: Press) {
    crate::windows::trace("a press is seen");
    SEEN.set(Some(Instant::now()));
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
    let now = Some(Instant::now());
    CLOSED.set(now);
    SEEN.set(now);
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

/// Whether the person pressed here no longer ago than one counts, whatever came for
/// it: a page that is slow asks late for that, and for each of two at once. Somebody
/// for whom an assistive program presses did not press here, and no system says of
/// that what a page cannot say as well.
pub(crate) fn was_one_lately() -> bool {
    SEEN.get().is_some_and(|at| at.elapsed() < COUNTS)
}

/// Sees what is pressed in `window` from now, and nothing that was before.
#[cfg(target_os = "linux")]
pub(crate) fn sees(window: &tauri::WebviewWindow) -> tauri::Result<()> {
    use gtk::gdk::EventType;
    use gtk::glib::Propagation;
    use gtk::prelude::WidgetExt as _;

    LAST.take();
    window.with_webview(|webview| {
        prism_platform::sees_keys();
        let were = Cell::new([None; MAY_WAIT]);
        webview.inner().connect_event(move |_, event| {
            let is_press = match event.event_type() {
                EventType::ButtonPress => event.button() == Some(1),
                EventType::TouchBegin => true,
                EventType::KeyPress => {
                    PRESSING.iter().any(|it| event.keyval() == Some(**it))
                        && goes_down(event, &were)
                }
                _ => false,
            };
            if is_press {
                is_one(event.clone());
            }
            Propagation::Proceed
        });
    })
}

/// How many presses a page may not have answered yet and each is still known.
#[cfg(target_os = "linux")]
const MAY_WAIT: usize = 16;

/// Whether `event` is of a key that goes down, and neither of one that is held
/// nor one that was here before: WebKit has GTK hand out a key once more that a
/// page made nothing of, whenever that page is done with it.
///
/// An X server says so itself. For Wayland GDK repeats a key that is held, with
/// the time at which that went down, so each time is one press: of those that
/// `were` it is none. Where neither is known it counts, as of a program that types
/// for its person and gives no time.
#[cfg(target_os = "linux")]
fn goes_down(event: &gtk::gdk::Event, were: &Cell<[Option<(u32, u16)>; MAY_WAIT]>) -> bool {
    use gtk::glib::prelude::ObjectExt as _;

    let Some(place) = event.keycode() else {
        return false;
    };
    let time = event.time();
    // What GDK calls a keyboard whose server it asks for all it has to say.
    let is_told = |it: gtk::gdk::Device| it.type_().name() == "GdkX11DeviceXI2";
    if event.device().is_some_and(is_told) {
        return prism_platform::went_down(time, place);
    }
    if time == 0 {
        return true;
    }
    let (this, mut all) = (Some((time, place)), were.get());
    let is_new = !all.contains(&this);
    if is_new {
        all.rotate_right(1);
        all[0] = this;
        were.set(all);
    }
    is_new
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

    /// What a page asks for late, as for the second of two presses, is for somebody
    /// who pressed by hand all the same.
    #[test]
    #[cfg(not(target_os = "linux"))]
    fn one_that_had_its_menu_was_lately_still() {
        assert!(!was_one_lately());
        is_one(());
        assert!(takes().is_some() && takes().is_none() && was_one_lately());
        SEEN.take();
        closed_a_menu();
        assert!(was_one_lately());
    }
}
