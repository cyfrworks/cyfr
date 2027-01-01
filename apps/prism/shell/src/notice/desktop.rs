// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: the desktop's own notifications, and the number that a dock shows at
//! the app's icon. Both go over the person's own bus.
//!
//! The last notification of a place is taken back before the next is given, so
//! that each is told of anew. A press on it is the desktop's, which hands over a
//! token of it (`crate::press`).

use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};

use gtk::gio::{self, BusType, DBusCallFlags, DBusConnection, DBusSignalFlags};
use gtk::glib::{self, MainContext, Variant};
use gtk::prelude::ToVariant as _;
use prism_host::app::NAME;
use tauri::AppHandle;
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};

use super::{ASKS, TITLE};
use crate::shell::held;
use crate::windows;

/// Who shows them, on the person's own bus, and by what.
const DESKTOP: &str = "org.freedesktop.Notifications";
const AT: &str = "/org/freedesktop/Notifications";

/// By what a dock is told the number: Ubuntu's, KDE's and others hear of it.
const DOCK: &str = "com.canonical.Unity.LauncherEntry";

/// What a press on the notification itself is called.
const PRESSED: &str = "default";

const WITHIN_MS: i32 = 5_000;
/// How long the program's end waits for the desktop, for each.
const ENDS_WITHIN_MS: i32 = 300;

/// Whether one of what is asked is there, or about to be.
static IS_ASKED: AtomicBool = AtomicBool::new(false);

/// Those that stand, by the desktop's number for each.
static STAND: Mutex<BTreeMap<u64, u32>> = Mutex::new(BTreeMap::new());

enum Does {
    Gives {
        place: u64,
        title: String,
        says: String,
    },
    TakesBack(u64),
    Counts(usize),
}

/// Who gives them and takes them back, one after the other.
static DESK: OnceLock<UnboundedSender<Does>> = OnceLock::new();

fn does(what: Does) {
    if let Some(desk) = DESK.get() {
        let _ = desk.send(what);
    }
}

pub(super) fn begin(app: &AppHandle) {
    let (tells, told) = unbounded_channel();
    if DESK.set(tells).is_ok() {
        MainContext::default().spawn_local(goes(app.clone(), told));
    }
}

pub(super) fn gives(place: u64, title: &str, says: &str) {
    if place == ASKS {
        IS_ASKED.store(true, Ordering::Release);
    }
    does(Does::Gives {
        place,
        title: title.to_owned(),
        says: says.to_owned(),
    });
}

pub(super) fn takes_back(place: u64) {
    if place == ASKS {
        IS_ASKED.store(false, Ordering::Release);
    }
    does(Does::TakesBack(place));
}

pub(super) fn counts(count: usize) {
    does(Does::Counts(count));
}

/// Whether their person hears by it alone. GNOME has nothing else for a window
/// that calls than a notification, which would say the same beside this one.
/// Elsewhere the window's entry calls too, and goes on: on X11 by the window
/// itself (`press::front`), and in any dock that hears of it by `number`.
pub(super) fn is_enough() -> bool {
    let is_gnome = || std::env::var("XDG_CURRENT_DESKTOP").is_ok_and(|it| names_gnome(&it));
    IS_ASKED.load(Ordering::Acquire) && is_gnome()
}

fn names_gnome(desktops: &str) -> bool {
    desktops.split(':').any(|name| name == "GNOME")
}

/// Takes back every one there is, and waits for that: the program ends next.
pub(super) fn ends() {
    let stand = std::mem::take(&mut *held(&STAND));
    if stand.is_empty() {
        return;
    }
    let Ok(bus) = gio::bus_get_sync(BusType::Session, gio::Cancellable::NONE) else {
        return;
    };
    for number in stand.into_values() {
        let _ = bus.call_sync(
            Some(DESKTOP),
            AT,
            DESKTOP,
            "CloseNotification",
            Some(&(number,).to_variant()),
            None,
            DBusCallFlags::NONE,
            ENDS_WITHIN_MS,
            gio::Cancellable::NONE,
        );
    }
}

async fn goes(app: AppHandle, mut told: UnboundedReceiver<Does>) {
    let press = Rc::new(RefCell::new(None));
    let mut waits = 0;
    let bus = gio::bus_get_future(BusType::Session).await;
    let _hears = bus.as_ref().ok().map(|bus| {
        let (app, press) = (app.clone(), press.clone());
        bus.subscribe_to_signal(
            Some(DESKTOP),
            Some(DESKTOP),
            None,
            Some(AT),
            None,
            DBusSignalFlags::NONE,
            move |signal| {
                let stand = held(&STAND).clone();
                let is_pressed = pressed(&stand, &press, signal.signal_name, signal.parameters);
                if let Some((place, press)) = is_pressed {
                    super::pressed(&app, place, press);
                }
            },
        )
    });
    while let Some(what) = told.recv().await {
        let (place, next) = match what {
            Does::Gives { place, title, says } => (place, Some((title, says))),
            Does::TakesBack(place) => (place, None),
            Does::Counts(count) => {
                waits = count;
                says_to_docks(&bus, waits);
                continue;
            }
        };
        if place == ASKS {
            says_to_docks(&bus, waits);
        }
        let last = held(&STAND).remove(&place);
        if let (Ok(bus), Some(last)) = (&bus, last) {
            let _ = asks(bus, "CloseNotification", &(last,).to_variant()).await;
        }
        let Some((title, says)) = next else {
            continue;
        };
        let given = match &bus {
            Ok(bus) => asks(bus, "Notify", &notification(&title, &says)).await,
            Err(why) => Err(why.clone()),
        };
        match given {
            Ok(number) => {
                if let Some(number) = number.try_child_get::<u32>(0).ok().flatten() {
                    held(&STAND).insert(place, number);
                }
            }
            Err(why) => {
                eprintln!("the desktop shows no notification: {why}");
                // What is asked has its person told by the window then.
                if place == ASKS {
                    IS_ASKED.store(false, Ordering::Release);
                    says_to_docks(&bus, waits);
                    windows::then(&app, windows::is_not_told);
                }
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

fn notification(title: &str, says: &str) -> Variant {
    let hints = HashMap::from([("desktop-entry", NAME.to_variant())]);
    let (replaces, actions, as_long_as_it_has_them) = (0_u32, [PRESSED, ""], -1_i32);
    (
        TITLE,
        replaces,
        NAME,
        title,
        says,
        actions.as_slice(),
        hints,
        as_long_as_it_has_them,
    )
        .to_variant()
}

fn says_to_docks(bus: &Result<DBusConnection, glib::Error>, waits: usize) {
    if let Ok(bus) = bus {
        let says = number(waits, IS_ASKED.load(Ordering::Acquire));
        let at = format!("/{}", NAME.replace('.', "/"));
        let _ = bus.emit_signal(None, &at, DOCK, "Update", Some(&says));
    }
}

/// What a dock is told: whose the number is, whether there is one, and whether
/// something is asked, for which the entry calls its person.
fn number(count: usize, is_asked: bool) -> Variant {
    let count = i64::try_from(count).unwrap_or_default();
    let says = HashMap::from([
        ("count", count.to_variant()),
        ("count-visible", (count > 0).to_variant()),
        ("urgent", is_asked.to_variant()),
    ]);
    (format!("application://{NAME}.desktop"), says).to_variant()
}

/// What the desktop says of the ones that `stand`: the token of a press comes
/// first, and then that it was pressed, which is answered with its place and
/// that.
fn pressed(
    stand: &BTreeMap<u64, u32>,
    press: &RefCell<Option<(u32, String)>>,
    signal: &str,
    of: &Variant,
) -> Option<(u64, Option<String>)> {
    let (number, word) = of.get::<(u32, String)>()?;
    let (place, _) = stand.iter().find(|(_, its)| **its == number)?;
    match signal {
        "ActivationToken" => {
            press.replace(Some((number, word)));
            None
        }
        "ActionInvoked" if word == PRESSED => {
            let its = press.take().filter(|(of, _)| *of == number);
            Some((*place, its.map(|(_, press)| press)))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_notification_says_its_two_lines_and_has_one_press() {
        let of = notification("Alice", "@mira sent a message.");
        assert_eq!(of.type_().as_str(), "(susssasa{sv}i)");
        assert_eq!(of.child_value(0).str(), Some("CYFR"));
        assert_eq!(of.child_value(3).str(), Some("Alice"));
        assert_eq!(of.child_value(4).str(), Some("@mira sent a message."));
        assert_eq!(
            of.child_value(5).get::<Vec<String>>().unwrap(),
            [PRESSED, ""]
        );
    }

    #[test]
    fn a_press_is_of_the_one_that_is_shown_and_has_its_token() {
        let stand = BTreeMap::from([(0, 7), (3, 8)]);
        let press = RefCell::new(None);
        let hears = |signal: &str, number: u32, word: &str| {
            pressed(&stand, &press, signal, &(number, word).to_variant())
        };
        // Another program's, or one that was taken back.
        assert_eq!(hears("ActivationToken", 6, "theirs"), None);
        assert_eq!(hears("ActionInvoked", 6, PRESSED), None);
        assert_eq!(hears("ActivationToken", 7, "a-press"), None);
        assert_eq!(
            hears("ActionInvoked", 7, PRESSED),
            Some((0, Some("a-press".to_owned())))
        );
        assert_eq!(hears("ActionInvoked", 7, PRESSED), Some((0, None)));
        // The token of one is none of the other's.
        assert_eq!(hears("ActivationToken", 7, "a-press"), None);
        assert_eq!(hears("ActionInvoked", 8, PRESSED), Some((3, None)));
        let closed = (7_u32, 2_u32).to_variant();
        assert_eq!(pressed(&stand, &press, "NotificationClosed", &closed), None);
    }

    #[test]
    fn a_dock_is_told_a_number_and_that_there_is_none() {
        for (count, is_seen, is_asked) in [(3, true, false), (1, true, true), (0, false, false)] {
            let of = number(count, is_asked);
            assert_eq!(of.type_().as_str(), "(sa{sv})");
            assert_eq!(
                of.child_value(0).str(),
                Some(&*format!("application://{NAME}.desktop"))
            );
            let says = glib::VariantDict::new(Some(&of.child_value(1)));
            assert_eq!(says.lookup::<i64>("count").unwrap(), Some(count as i64));
            assert_eq!(says.lookup::<bool>("count-visible").unwrap(), Some(is_seen));
            assert_eq!(says.lookup::<bool>("urgent").unwrap(), Some(is_asked));
        }
    }

    #[test]
    fn gnome_is_known_by_any_of_the_names_a_desktop_has() {
        assert!(names_gnome("GNOME"));
        assert!(names_gnome("ubuntu:GNOME"));
        assert!(!names_gnome("KDE"));
        assert!(!names_gnome(""));
    }
}
