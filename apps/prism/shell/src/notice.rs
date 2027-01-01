// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: what the desktop tells a person of who is at another program, while
//! what CYFR asks waits behind its window (`crate::windows`).
//!
//! It is the desktop's own notification, one at a time: the last is taken
//! back before the next is given, so that each is told of anew, and it goes as
//! they come, or as what it says is so no more. It says that something is there,
//! and never whose or what: others may see that screen. A press on it is the
//! desktop's, which hands over a token of it (`crate::press`).

use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};

use gtk::gio::{self, BusType, DBusCallFlags, DBusConnection, DBusSignalFlags};
use gtk::glib::{self, MainContext, Variant};
use gtk::prelude::ToVariant as _;
use prism_host::realm::Calls;
use tauri::AppHandle;
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};

use crate::windows;

/// Who shows them, on the person's own bus, and by what.
const DESKTOP: &str = "org.freedesktop.Notifications";
const AT: &str = "/org/freedesktop/Notifications";

const TITLE: &str = "CYFR";
/// The entry that the package has in the desktop's menu, and its picture.
const ENTRY: &str = "run.cyfr.app";
/// What a press on the notification itself is called.
const PRESSED: &str = "default";

const WITHIN_MS: i32 = 5_000;

/// Whether one is there, or about to be.
static IS_THERE: AtomicBool = AtomicBool::new(false);

const fn says(what: Calls) -> &'static str {
    match what {
        Calls::Card => "Something is waiting for your answer.",
        Calls::Word => "CYFR has something to tell you.",
        Calls::SignedOut => "You were signed out.",
    }
}

/// The one that is shown, by the desktop's number, and the token of the press
/// on it.
#[derive(Default)]
struct Shown {
    number: Option<u32>,
    press: Option<String>,
}

/// Gives one that calls for `what`. It is of the thread that has the windows.
pub(crate) fn gives(app: &AppHandle, what: Calls) {
    IS_THERE.store(true, Ordering::Release);
    let _ = desk(app).send(Some(what));
}

/// Takes the last one back, where one is there.
pub(crate) fn takes_back(app: &AppHandle) {
    if IS_THERE.swap(false, Ordering::AcqRel) {
        let _ = desk(app).send(None);
    }
}

/// Whether their person hears by it alone. GNOME has nothing else for a window
/// that calls than a notification, which would say the same beside this one.
/// Elsewhere the window's entry calls too, and goes on.
pub(crate) fn is_enough() -> bool {
    let is_gnome = || std::env::var("XDG_CURRENT_DESKTOP").is_ok_and(|it| names_gnome(&it));
    IS_THERE.load(Ordering::Acquire) && is_gnome()
}

fn names_gnome(desktops: &str) -> bool {
    desktops.split(':').any(|name| name == "GNOME")
}

/// Who gives them and takes them back, one after the other.
fn desk(app: &AppHandle) -> &'static UnboundedSender<Option<Calls>> {
    static DESK: OnceLock<UnboundedSender<Option<Calls>>> = OnceLock::new();
    DESK.get_or_init(|| {
        let (tells, told) = unbounded_channel();
        MainContext::default().spawn_local(goes(app.clone(), told));
        tells
    })
}

async fn goes(app: AppHandle, mut told: UnboundedReceiver<Option<Calls>>) {
    let shown = Rc::new(RefCell::new(Shown::default()));
    let bus = gio::bus_get_future(BusType::Session).await;
    let _hears = bus.as_ref().ok().map(|bus| {
        let (app, shown) = (app.clone(), shown.clone());
        bus.subscribe_to_signal(
            Some(DESKTOP),
            Some(DESKTOP),
            None,
            Some(AT),
            None,
            DBusSignalFlags::NONE,
            move |signal| {
                if let Some(press) = pressed(&shown, signal.signal_name, signal.parameters) {
                    windows::front(&app, press);
                }
            },
        )
    });
    while let Some(what) = told.recv().await {
        let last = shown.take().number;
        if let (Ok(bus), Some(last)) = (&bus, last) {
            let _ = asks(bus, "CloseNotification", &(last,).to_variant()).await;
        }
        let Some(what) = what else {
            continue;
        };
        let given = match &bus {
            Ok(bus) => asks(bus, "Notify", &notification(what)).await,
            Err(why) => Err(why.clone()),
        };
        match given {
            Ok(number) => shown.borrow_mut().number = number.try_child_get(0).ok().flatten(),
            // A desktop that shows none has its person told by the window.
            Err(why) => {
                eprintln!("the desktop shows no notification: {why}");
                IS_THERE.store(false, Ordering::Release);
                windows::calls_from(&app);
            }
        }
    }
}

async fn asks(bus: &DBusConnection, what: &str, of: &Variant) -> Result<Variant, glib::Error> {
    let desktop = Some(DESKTOP);
    let flags = DBusCallFlags::NONE;
    bus.call_future(desktop, AT, DESKTOP, what, Some(of), None, flags, WITHIN_MS)
        .await
}

fn notification(what: Calls) -> Variant {
    let hints = HashMap::from([("desktop-entry", ENTRY.to_variant())]);
    let (replaces, actions, as_long_as_it_has_them) = (0_u32, [PRESSED, ""], -1_i32);
    (
        TITLE,
        replaces,
        ENTRY,
        TITLE,
        says(what),
        actions.as_slice(),
        hints,
        as_long_as_it_has_them,
    )
        .to_variant()
}

/// What the desktop says of the one that is `shown`: the token of a press
/// comes first, and then that it was pressed, which is answered with that.
fn pressed(shown: &RefCell<Shown>, signal: &str, of: &Variant) -> Option<Option<String>> {
    let (number, word) = of.get::<(u32, String)>()?;
    let mut shown = shown.borrow_mut();
    if shown.number != Some(number) {
        return None;
    }
    match signal {
        "ActivationToken" => {
            shown.press = Some(word);
            None
        }
        "ActionInvoked" if word == PRESSED => Some(shown.press.take()),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_notification_says_that_something_is_there_and_no_more() {
        for (what, text) in [
            (Calls::Card, "Something is waiting for your answer."),
            (Calls::Word, "CYFR has something to tell you."),
            (Calls::SignedOut, "You were signed out."),
        ] {
            let of = notification(what);
            assert_eq!(of.type_().as_str(), "(susssasa{sv}i)");
            assert_eq!(of.child_value(3).str(), Some("CYFR"));
            assert_eq!(of.child_value(4).str(), Some(text));
        }
    }

    #[test]
    fn a_press_is_of_the_one_that_is_shown_and_has_its_token() {
        let shown = RefCell::new(Shown {
            number: Some(7),
            press: None,
        });
        let hears = |signal: &str, number: u32, word: &str| {
            pressed(&shown, signal, &(number, word).to_variant())
        };
        // Another program's, or one that was taken back.
        assert_eq!(hears("ActivationToken", 6, "theirs"), None);
        assert_eq!(hears("ActionInvoked", 6, PRESSED), None);
        assert_eq!(hears("ActivationToken", 7, "a-press"), None);
        assert_eq!(
            hears("ActionInvoked", 7, PRESSED),
            Some(Some("a-press".to_owned()))
        );
        assert_eq!(hears("ActionInvoked", 7, PRESSED), Some(None));
        let closed = (7_u32, 2_u32).to_variant();
        assert_eq!(pressed(&shown, "NotificationClosed", &closed), None);
    }

    #[test]
    fn gnome_is_known_by_any_of_the_names_a_desktop_has() {
        assert!(names_gnome("GNOME"));
        assert!(names_gnome("ubuntu:GNOME"));
        assert!(!names_gnome("KDE"));
        assert!(!names_gnome(""));
    }
}
