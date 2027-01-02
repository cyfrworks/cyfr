// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: the picture in the desktop's panel. The app offers it over its person's
//! own bus, by what KDE, Ubuntu and others have for that (StatusNotifierItem), and
//! its menu by another (dbusmenu). Who shows them comes and goes: whoever does is
//! told of it as they come.
//!
//! Whoever shows one lets it go as the one that offered it leaves the bus, and by
//! nothing else. So it is offered by a connection of its own, which is closed where
//! the picture is not to be there any more.
//!
//! A press hands over the desktop's token of it first, where it has one, so that
//! the window comes to the front by it (`crate::press`).

use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use gtk::gio::{
    self, BusNameWatcherFlags, BusType, Cancellable, DBusCallFlags, DBusConnection,
    DBusConnectionFlags, DBusError, DBusMethodInvocation, DBusNodeInfo, DBusSignalFlags,
    SignalSubscription, WatcherId,
};
use gtk::glib::{self, MainContext, Variant, VariantTy};
use gtk::prelude::ToVariant as _;
use prism_host::app::NAME;
use prism_host::system::page::Seen;
use tauri::{AppHandle, Manager as _};

use super::{OPEN, PICTURES, QUIT, TITLE};
use crate::shell::held;
use crate::{Shell, windows};

/// Who shows the pictures, and by what it is told of one.
const WATCHER: &str = "org.kde.StatusNotifierWatcher";
const WATCHER_AT: &str = "/StatusNotifierWatcher";

const ITEM: &str = "org.kde.StatusNotifierItem";
const ITEM_AT: &str = "/StatusNotifierItem";
const MENU: &str = "com.canonical.dbusmenu";
const MENU_AT: &str = "/StatusNotifierItem/Menu";

const WITHIN_MS: i32 = 5_000;
/// How long after each time that it took none it is asked again.
const AGAIN_AFTER: [Duration; 5] = [
    Duration::from_secs(1),
    Duration::from_secs(5),
    Duration::from_secs(15),
    Duration::from_secs(60),
    Duration::ZERO,
];

const OFFERS: &str = r#"<node>
  <interface name="org.kde.StatusNotifierItem">
    <property name="Category" type="s" access="read"/>
    <property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="WindowId" type="i" access="read"/>
    <property name="IconName" type="s" access="read"/>
    <property name="IconPixmap" type="a(iiay)" access="read"/>
    <property name="OverlayIconName" type="s" access="read"/>
    <property name="OverlayIconPixmap" type="a(iiay)" access="read"/>
    <property name="AttentionIconName" type="s" access="read"/>
    <property name="AttentionIconPixmap" type="a(iiay)" access="read"/>
    <property name="AttentionMovieName" type="s" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    <property name="ItemIsMenu" type="b" access="read"/>
    <property name="Menu" type="o" access="read"/>
    <method name="ProvideXdgActivationToken"><arg name="token" type="s" direction="in"/></method>
    <method name="ContextMenu"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
    <method name="Activate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
    <method name="SecondaryActivate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
    <method name="Scroll"><arg type="i" direction="in"/><arg type="s" direction="in"/></method>
    <signal name="NewIcon"/>
  </interface>
  <interface name="com.canonical.dbusmenu">
    <property name="Version" type="u" access="read"/>
    <property name="TextDirection" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconThemePath" type="as" access="read"/>
    <method name="GetLayout">
      <arg type="i" direction="in"/><arg type="i" direction="in"/><arg type="as" direction="in"/>
      <arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/>
    </method>
    <method name="GetGroupProperties">
      <arg type="ai" direction="in"/><arg type="as" direction="in"/>
      <arg type="a(ia{sv})" direction="out"/>
    </method>
    <method name="GetProperty">
      <arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/>
    </method>
    <method name="Event">
      <arg type="i" direction="in"/><arg type="s" direction="in"/>
      <arg type="v" direction="in"/><arg type="u" direction="in"/>
    </method>
    <method name="EventGroup">
      <arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/>
    </method>
    <method name="AboutToShow">
      <arg type="i" direction="in"/><arg type="b" direction="out"/>
    </method>
    <method name="AboutToShowGroup">
      <arg type="ai" direction="in"/><arg type="ai" direction="out"/><arg type="ai" direction="out"/>
    </method>
  </interface>
</node>"#;

/// Whether the picture is to be there, and whether it has its dot.
static STANDS: AtomicBool = AtomicBool::new(false);
static WAITS: AtomicBool = AtomicBool::new(false);
/// Whether somebody shows it, once that is known.
static IS_SHOWN: Mutex<Option<bool>> = Mutex::new(None);

/// How long it may take until it is. A panel that says nothing by then shows none.
const KNOWN_WITHIN: Duration = Duration::from_secs(2);
/// Whether a window is closed again as it is known.
static AWAITS: AtomicBool = AtomicBool::new(false);

/// What the picture is offered by, and whose word is heard there.
struct Offer {
    bus: DBusConnection,
    watches: WatcherId,
    _hears: [SignalSubscription; 2],
}

thread_local! {
    /// The one there is now, on the thread that has the windows.
    static OFFER: RefCell<Option<Offer>> = const { RefCell::new(None) };
}

pub(super) fn seen(_app: &AppHandle) -> Seen {
    let is = STANDS.load(Ordering::Acquire) && *held(&IS_SHOWN) == Some(true);
    if is { Seen::Panel } else { Seen::Nowhere }
}

/// Whether somebody shows it is known, or is another than it was.
fn shows(app: &AppHandle, is: bool) {
    if held(&IS_SHOWN).replace(is) != Some(is) {
        super::tells(app);
    }
}

pub(super) fn is_awaited(app: &AppHandle, label: &str) -> bool {
    let is_known = || held(&IS_SHOWN).is_some();
    if !STANDS.load(Ordering::Acquire) || is_known() {
        return false;
    }
    if !AWAITS.swap(true, Ordering::AcqRel) {
        let (app, label) = (app.clone(), label.to_owned());
        MainContext::default().spawn_local(async move {
            let until = Instant::now() + KNOWN_WITHIN;
            while !is_known() && Instant::now() < until {
                glib::timeout_future(Duration::from_millis(50)).await;
            }
            if !is_known() {
                shows(&app, false);
            }
            AWAITS.store(false, Ordering::Release);
            if let Some(window) = app.get_webview_window(&label) {
                let _ = window.close();
            }
        });
    }
    true
}

pub(super) fn waits(app: &AppHandle, is: bool) {
    if WAITS.swap(is, Ordering::AcqRel) == is {
        return;
    }
    let _ = app.run_on_main_thread(|| {
        OFFER.with_borrow(|offer| {
            if let Some(Offer { bus, .. }) = offer {
                let _ = bus.emit_signal(None, ITEM_AT, ITEM, "NewIcon", None);
            }
        });
    });
}

pub(super) fn stands(app: &AppHandle, is: bool) {
    if STANDS.swap(is, Ordering::AcqRel) == is {
        return;
    }
    let app = app.clone();
    let _ = app.clone().run_on_main_thread(move || {
        takes_back();
        MainContext::default().spawn_local(async move {
            // It may be turned off again by the time that the bus answers.
            if STANDS.load(Ordering::Acquire)
                && let Err(why) = offers(&app).await
            {
                eprintln!("there is no picture in the panel: {why}");
                shows(&app, false);
            }
        });
    });
}

/// The app offers no picture any more.
fn takes_back() {
    if let Some(Offer { bus, watches, .. }) = OFFER.take() {
        gio::bus_unwatch_name(watches);
        bus.close(Cancellable::NONE, |_| ());
    }
    *held(&IS_SHOWN) = None;
}

/// Offers the picture, and tells whoever shows them, now and as often as another
/// comes to.
async fn offers(app: &AppHandle) -> Result<(), glib::Error> {
    let at = gio::dbus_address_get_for_bus_sync(BusType::Session, Cancellable::NONE)?;
    let flags =
        DBusConnectionFlags::AUTHENTICATION_CLIENT | DBusConnectionFlags::MESSAGE_BUS_CONNECTION;
    let bus = DBusConnection::for_address_future(&at, flags, None).await?;
    is_offered(app, &bus)?;
    let hears = |signal| {
        let (by, at, all) = (Some(WATCHER), Some(WATCHER_AT), DBusSignalFlags::NONE);
        let app = app.clone();
        bus.subscribe_to_signal(by, by, Some(signal), at, None, all, move |it| {
            looks(&app, it.connection);
        })
    };
    let (comes, goes) = (app.clone(), app.clone());
    let offer = Offer {
        _hears: [
            hears("StatusNotifierHostRegistered"),
            hears("StatusNotifierHostUnregistered"),
        ],
        watches: gio::bus_watch_name_on_connection(
            &bus,
            WATCHER,
            BusNameWatcherFlags::NONE,
            move |bus, _, _| tells(&comes, &bus),
            move |_, _| shows(&goes, false),
        ),
        bus,
    };
    // Another may have come there meanwhile, and there is one.
    takes_back();
    OFFER.set(Some(offer));
    if !STANDS.load(Ordering::Acquire) {
        takes_back();
    }
    Ok(())
}

fn is_offered(app: &AppHandle, bus: &DBusConnection) -> Result<(), glib::Error> {
    let offers = DBusNodeInfo::for_xml(OFFERS)?;
    // The token of a press comes before what it is of.
    let press = Rc::new(RefCell::new(None));
    for (name, at) in [(ITEM, ITEM_AT), (MENU, MENU_AT)] {
        let Some(interface) = offers.lookup_interface(name) else {
            continue;
        };
        let (app, press) = (app.clone(), press.clone());
        bus.register_object(at, &interface)
            .property(|_, _, _, interface, name| match interface {
                ITEM => of_the_item(name, WAITS.load(Ordering::Acquire)),
                _ => of_the_menu(name),
            })
            .method_call(move |_, _, _, interface, method, given, answer| {
                let (says, does) = match interface {
                    Some(ITEM) => (Ok(None), pressed(method, &given, &press)),
                    _ => (answered(method, &given), chosen(method, &given)),
                };
                replies(answer, says);
                match does {
                    Some(Does::Opens) => windows::comes(&app, press.take()),
                    Some(Does::Quits) => {
                        if let Some(shell) = app.try_state::<Shell>() {
                            shell.quits(windows::By::Desktop(press.take()));
                        }
                    }
                    None => {}
                }
            })
            .build()?;
    }
    Ok(())
}

fn replies(answer: DBusMethodInvocation, says: Result<Option<Variant>, &'static str>) {
    match says {
        Ok(says) => answer.return_value(says.as_ref()),
        Err(why) => answer.return_error(DBusError::InvalidArgs, why),
    }
}

/// Tells whoever shows the pictures of this one, and looks whether anybody does. One
/// that comes up itself just now may not answer yet.
fn tells(app: &AppHandle, bus: &DBusConnection) {
    let Some(name) = bus.unique_name() else {
        return;
    };
    let (app, its) = (app.clone(), bus.clone());
    MainContext::default().spawn_local(async move {
        let of = (&*name,).to_variant();
        for wait in AGAIN_AFTER {
            match asks(&its, WATCHER, "RegisterStatusNotifierItem", &of).await {
                Ok(_) => return looks(&app, &its),
                Err(_) if its.is_closed() => return,
                Err(why) => eprintln!("the panel takes no picture: {why}"),
            }
            glib::timeout_future(wait).await;
        }
    });
}

/// Whether there is a panel that shows them, by the word of whoever knows.
fn looks(app: &AppHandle, bus: &DBusConnection) {
    let (app, its) = (app.clone(), bus.clone());
    MainContext::default().spawn_local(async move {
        let of = (WATCHER, "IsStatusNotifierHostRegistered").to_variant();
        let told = asks(&its, "org.freedesktop.DBus.Properties", "Get", &of).await;
        let is = told
            .ok()
            .and_then(|it| it.try_child_value(0)?.as_variant()?.get::<bool>());
        if !its.is_closed() {
            shows(&app, is == Some(true));
        }
    });
}

async fn asks(
    bus: &DBusConnection,
    interface: &str,
    what: &str,
    of: &Variant,
) -> Result<Variant, glib::Error> {
    let flags = DBusCallFlags::NONE;
    let (to, of) = (Some(WATCHER), Some(of));
    bus.call_future(to, WATCHER_AT, interface, what, of, None, flags, WITHIN_MS)
        .await
}

enum Does {
    Opens,
    Quits,
}

/// What a press on the picture has done. The desktop's token of it is kept for
/// that, and so is the one of a press in its menu.
fn pressed(method: &str, given: &Variant, press: &RefCell<Option<String>>) -> Option<Does> {
    match method {
        "ProvideXdgActivationToken" => {
            let (token,) = given.get::<(String,)>()?;
            press.replace(crate::press::read(token.as_ref()));
            None
        }
        "Activate" | "SecondaryActivate" => Some(Does::Opens),
        _ => None,
    }
}

/// How a picture goes over the bus: its size, and each of its points as alpha, red,
/// green and blue.
fn pixmap(waits: bool) -> Variant {
    let picture = &PICTURES[usize::from(waits)];
    let (points, _) = picture.rgba().as_chunks::<4>();
    let points: Vec<u8> = points
        .iter()
        .flat_map(|[red, green, blue, alpha]| [*alpha, *red, *green, *blue])
        .collect();
    let size = |of: u32| i32::try_from(of).unwrap_or_default();
    vec![(size(picture.width()), size(picture.height()), points)].to_variant()
}

fn no_pixmap() -> Variant {
    Vec::<(i32, i32, Vec<u8>)>::new().to_variant()
}

fn of_the_item(name: &str, waits: bool) -> Variant {
    match name {
        "Category" => "Communications".to_variant(),
        "Id" => NAME.to_variant(),
        "Title" => TITLE.to_variant(),
        "Status" => "Active".to_variant(),
        "WindowId" => 0_i32.to_variant(),
        "IconPixmap" => pixmap(waits),
        "OverlayIconPixmap" | "AttentionIconPixmap" => no_pixmap(),
        "ToolTip" => Variant::tuple_from_iter([
            "".to_variant(),
            no_pixmap(),
            TITLE.to_variant(),
            "".to_variant(),
        ]),
        "ItemIsMenu" => false.to_variant(),
        "Menu" => glib::variant::ObjectPath::try_from(MENU_AT)
            .expect("it is a path")
            .to_variant(),
        // A name of a picture, of which it has none.
        _ => "".to_variant(),
    }
}

/// The lines of its menu, by their numbers there. The menu itself is none of them.
const LINES: [(i32, &str); 2] = [(1, OPEN), (2, QUIT)];

fn of_the_menu(name: &str) -> Variant {
    match name {
        "Version" => 3_u32.to_variant(),
        "TextDirection" => "ltr".to_variant(),
        "Status" => "normal".to_variant(),
        _ => Vec::<String>::new().to_variant(),
    }
}

/// What the line `number` says of itself. The menu itself says that it has lines.
fn line(number: i32) -> Option<HashMap<&'static str, Variant>> {
    if number == 0 {
        return Some(HashMap::from([(
            "children-display",
            "submenu".to_variant(),
        )]));
    }
    let (_, label) = LINES.into_iter().find(|(its, _)| *its == number)?;
    Some(HashMap::from([("label", label.to_variant())]))
}

/// The line `number`, and where it is the menu itself and has them all.
fn layout(number: i32, has_lines: bool) -> Option<Variant> {
    let lines = LINES.into_iter().filter(|_| number == 0 && has_lines);
    let lines = lines.filter_map(|(number, _)| layout(number, false));
    // Each goes as a value of any type.
    let lines = lines.map(|line| Variant::from_variant(&line));
    Some(Variant::tuple_from_iter([
        number.to_variant(),
        line(number)?.to_variant(),
        Variant::array_from_iter_with_type(VariantTy::VARIANT, lines),
    ]))
}

const NO_LINE: &str = "there is no such line";

/// What the menu answers of itself.
fn answered(method: &str, given: &Variant) -> Result<Option<Variant>, &'static str> {
    Ok(match method {
        "GetLayout" => {
            let (number, depth, _) = given.get::<(i32, i32, Vec<String>)>().ok_or(NO_LINE)?;
            let layout = layout(number, depth != 0).ok_or(NO_LINE)?;
            Some(Variant::tuple_from_iter([1_u32.to_variant(), layout]))
        }
        "GetGroupProperties" => {
            let (numbers, _) = given.get::<(Vec<i32>, Vec<String>)>().ok_or(NO_LINE)?;
            let all = [0].into_iter().chain(LINES.map(|(number, _)| number));
            let asked = all.filter(|it| numbers.is_empty() || numbers.contains(it));
            let says: Vec<_> = asked.filter_map(|it| Some((it, line(it)?))).collect();
            Some((says,).to_variant())
        }
        "GetProperty" => {
            let (number, name) = given.get::<(i32, String)>().ok_or(NO_LINE)?;
            let says = line(number).ok_or(NO_LINE)?.remove(&*name).ok_or(NO_LINE)?;
            Some(Variant::tuple_from_iter([Variant::from_variant(&says)]))
        }
        "EventGroup" => Some((Vec::<i32>::new(),).to_variant()),
        "AboutToShow" => Some((false,).to_variant()),
        "AboutToShowGroup" => Some((Vec::<i32>::new(), Vec::<i32>::new()).to_variant()),
        _ => None,
    })
}

/// What its person chose there.
fn chosen(method: &str, given: &Variant) -> Option<Does> {
    let events = match method {
        "Event" => vec![given.clone()],
        "EventGroup" => given.child_value(0).iter().collect(),
        _ => return None,
    };
    let chosen = events.iter().find_map(|event| {
        let what = event.child_value(1);
        let is_chosen = what.str() == Some("clicked");
        event.child_value(0).get::<i32>().filter(|_| is_chosen)
    })?;
    match LINES.into_iter().find(|(its, _)| *its == chosen)? {
        (_, OPEN) => Some(Does::Opens),
        (_, _) => Some(Does::Quits),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What is offered is of the types that it says.
    #[test]
    fn each_property_is_of_the_type_that_it_is_offered_as() {
        let between = |line: &'static str, before: &str| {
            let (_, rest) = line.split_once(before)?;
            rest.split('"').next()
        };
        let mut interface = "";
        let mut count = 0;
        for line in OFFERS.lines() {
            interface = between(line, r#"<interface name=""#).unwrap_or(interface);
            let Some(name) = between(line, r#"<property name=""#) else {
                continue;
            };
            let is = match interface {
                ITEM => of_the_item(name, true),
                _ => of_the_menu(name),
            };
            assert_eq!(
                Some(is.type_().as_str()),
                between(line, r#"type=""#),
                "{name}"
            );
            count += 1;
        }
        assert_eq!(count, 19);
    }

    #[test]
    fn the_picture_goes_with_its_size_and_its_dot() {
        let of = |waits| {
            let all = pixmap(waits).get::<Vec<(i32, i32, Vec<u8>)>>().unwrap();
            let [(width, height, points)] = &all[..] else {
                panic!("one picture")
            };
            assert_eq!(points.len(), usize::try_from(width * height * 4).unwrap());
            points.clone()
        };
        assert_ne!(of(false), of(true));
    }

    #[test]
    fn the_menu_opens_the_app_and_quits_it() {
        let asked = (0_i32, -1_i32, Vec::<String>::new()).to_variant();
        let says = answered("GetLayout", &asked).unwrap().unwrap();
        assert_eq!(says.type_().as_str(), "(u(ia{sv}av))");
        let lines = says.child_value(1).child_value(2);
        let labels: Vec<_> = lines
            .iter()
            .map(|line| {
                let (_, says, _) = line
                    .as_variant()
                    .and_then(|it| it.get::<(i32, HashMap<String, Variant>, Vec<Variant>)>())
                    .expect("a line is no more wrapped than that");
                says["label"].get::<String>().unwrap()
            })
            .collect();
        assert_eq!(labels, [OPEN, QUIT]);
        let gone = (7_i32, -1_i32, Vec::<String>::new()).to_variant();
        assert!(answered("GetLayout", &gone).is_err());
        let all = (Vec::<i32>::new(), Vec::<String>::new()).to_variant();
        let says = answered("GetGroupProperties", &all).unwrap().unwrap();
        assert_eq!(says.type_().as_str(), "(a(ia{sv}))");
        let label = answered("GetProperty", &(2_i32, "label").to_variant()).unwrap();
        assert_eq!(label.unwrap().type_().as_str(), "(v)");

        let event = |number: i32, what: &str| {
            let of = (
                number,
                what,
                Variant::from_variant(&0_i32.to_variant()),
                1_u32,
            );
            chosen("Event", &of.to_variant())
        };
        assert!(matches!(event(1, "clicked"), Some(Does::Opens)));
        assert!(matches!(event(2, "clicked"), Some(Does::Quits)));
        assert!(event(1, "hovered").is_none() && event(0, "clicked").is_none());
    }

    #[test]
    fn a_press_has_the_desktops_token_of_it() {
        let press = RefCell::new(None);
        let at = (3_i32, 4_i32).to_variant();
        let token = ("a-press",).to_variant();
        assert!(pressed("ProvideXdgActivationToken", &token, &press).is_none());
        assert!(matches!(
            pressed("Activate", &at, &press),
            Some(Does::Opens)
        ));
        assert_eq!(press.take().as_deref(), Some("a-press"));
        // A desktop that has none may say so by an empty one.
        press.replace(Some("the-last".into()));
        let none = ("",).to_variant();
        assert!(pressed("ProvideXdgActivationToken", &none, &press).is_none());
        assert_eq!(press.take(), None);
        assert!(pressed("ContextMenu", &at, &press).is_none());
    }
}
