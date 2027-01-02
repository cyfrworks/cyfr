// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The two windows. Each holds one WebView of its own label, made for one
//! embedded document that it never leaves, and keeps nothing: its store is
//! made with it and goes with it.

use std::sync::Mutex;
#[cfg(target_os = "macos")]
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
#[cfg(not(target_os = "macos"))]
use std::time::Duration;
use std::time::Instant;

use prism_host::commands::{DOCUMENT_START, MAIN, SYSTEM, document_of, is_embedded};
use prism_host::realm::sight::Closes;
use prism_host::realm::{Calls, Homes};
#[cfg(target_os = "macos")]
use prism_platform::InDock;
#[cfg(windows)]
use tauri::webview::PlatformWebview;
use tauri::webview::{NewWindowResponse, PermissionResponse};
use tauri::{
    AppHandle, Manager as _, Resource, UserAttentionType, WebviewUrl, WebviewWindowBuilder,
    WindowEvent,
};

#[cfg(target_os = "linux")]
use crate::popups;
use crate::shell::held;
use crate::{Shell, presses, refuse};

#[cfg(test)]
mod order;
mod sees;
mod turns;
mod whose;

use sees::{App, Asks, Came, Happens, Sees, Stands, sees};
pub(crate) use turns::{Does, led};
pub use turns::{Turn, at_once, then};
#[cfg(target_os = "linux")]
pub(crate) use whose::starts_unasked;
use whose::{Keyboard, Place, attends};

/// Whether the keyboard was handed on to the window that asks since it came
/// to CYFR, or since that window was made. A desktop that gives it straight
/// back to the application is not answered by handing it on again.
static WAS_HANDED_ON: AtomicBool = AtomicBool::new(false);

/// Whether the application's window was put away as its page ended by
/// itself: the one made in its place does not come up by itself either.
static WAS_PUT_AWAY: AtomicBool = AtomicBool::new(false);

/// Whether a window of CYFR's has had the keyboard since the program was started.
static WAS_HERE: AtomicBool = AtomicBool::new(false);

/// Whether something is there that the person has not seen, by the word of the
/// application.
static IS_UNREAD: AtomicBool = AtomicBool::new(false);

/// Whether the application's window stands without its page, until its person
/// comes to CYFR (`leaves`).
static IS_LEFT: AtomicBool = AtomicBool::new(false);

/// Whether the application's window is about to go (`lets_go`). It is there yet, and
/// nothing may be made to belong to it, or wait behind it.
static IS_GOING: AtomicBool = AtomicBool::new(false);

/// Whether the one that asks is about to.
static ASKS_NO_MORE: AtomicBool = AtomicBool::new(false);

/// What it says meanwhile.
#[cfg(target_os = "linux")]
const LEFT: &str = "Press here to continue.";

/// Whether its person closed the application's window and the app goes on: that
/// window is out of their sight, and so is one that is made in its place.
static IS_CLOSED: AtomicBool = AtomicBool::new(false);

/// Whether the menu at the name is open. It has the keyboard then, which is
/// CYFR's though none of its windows says so.
#[cfg(target_os = "linux")]
static IN_MENU: AtomicBool = AtomicBool::new(false);

/// The menu at the name comes up, or it is gone: its person is back at the
/// application then, or went to another program past it.
#[cfg(target_os = "linux")]
pub(crate) fn has_menu(app: &AppHandle, is_open: bool) {
    IN_MENU.store(is_open, Ordering::Release);
    if !is_open {
        turns::decides(app);
    }
}

fn is_in_menu() -> bool {
    #[cfg(target_os = "linux")]
    let is = IN_MENU.load(Ordering::Acquire);
    #[cfg(not(target_os = "linux"))]
    let is = false;
    is
}

/// The host is told first of all whether its person is here as the program
/// starts. No window of its own has said so yet.
pub(crate) fn starts(app: &AppHandle) {
    attends(app, is_here());
}

/// Whether they pressed at a window of CYFR's as they did last.
static WERE_AT_ONE: AtomicBool = AtomicBool::new(false);

/// Whether the application's window came to be seen since.
static IS_NEW: AtomicBool = AtomicBool::new(false);

/// Whether it is shown again on Wayland, and had no keyboard since. A desktop has it
/// there a while later, and what asks meanwhile would be there before it, and under it.
#[cfg(target_os = "linux")]
static COMES_BACK: AtomicBool = AtomicBool::new(false);

/// Its person presses for CYFR: on a notice, on its picture or in a menu of that, in
/// a Mac's Dock or its menu bar, to close a window or to quit, wherever they are, or
/// back from a page that the app sent them to. They count as being here before a
/// window says that it has the keyboard, so that what the host shows them next comes
/// before them by that, and no notice tells them of it. Where no window has it a
/// moment later they did not come, and are called for what waits.
pub fn pressed(turn: &Turn<'_>) {
    let was = whose::is_now(turn, |it| it.pressed(Instant::now()));
    WERE_AT_ONE.store(was.is_at_one(), Ordering::Release);
    IS_NEW.store(false, Ordering::Release);
    if let Keyboard::Coming(until) = whose::now() {
        turns::later(turn.app(), until, |_| ());
    }
    attends(turn.app(), true);
}

/// Whether the window of `label` has the keyboard.
pub(crate) fn is_at(app: &AppHandle, label: &'static str) -> bool {
    whose::now() == Keyboard::In(label) && app.get_webview_window(label).is_some()
}

/// Its person closes the window of `label`: the application's, or the host's where
/// that is the only one. Answers whether the window is not to go by that. The app
/// goes on out of their sight, or the program ends; and something may be asked or
/// said first. A desktop that ends their session closes each window too, and has
/// the program end.
fn stays_open(turn: &Turn<'_>, shell: &Shell, label: &str) -> bool {
    let app = turn.app();
    if prism_platform::session_ends() {
        return shell.quits(By::Desktop(None));
    }
    // A panel that has not said yet whether it shows the app is waited for, and the
    // window is closed again then.
    #[cfg(target_os = "linux")]
    if crate::tray::is_awaited(app, label) {
        return true;
    }
    match shell.closes(label == SYSTEM, crate::tray::seen(app)) {
        Closes::Ends => false,
        // What is said first comes before them by that press, and is no news to them.
        Closes::Held => true,
        // The application's is only out of sight, with its page as it is.
        Closes::Unseen => true,
        Closes::Closed => {
            lets_go(turn, label);
            false
        }
    }
}

/// How often it is asked whether the app is seen still, while its window is closed.
#[cfg(not(target_os = "macos"))]
const LOOKS_AFTER: Duration = Duration::from_secs(5);

/// How often the window was closed: only the last time is looked after.
#[cfg(not(target_os = "macos"))]
static CLOSED: AtomicUsize = AtomicUsize::new(0);

/// Asks again and again whether the app is seen where its person was told, for as
/// long as its window is closed. A Mac's Dock has it while it runs.
#[cfg(not(target_os = "macos"))]
fn looks_after(app: &AppHandle) {
    let nth = CLOSED.fetch_add(1, Ordering::AcqRel) + 1;
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        loop {
            tokio::time::sleep(LOOKS_AFTER).await;
            if !is_closed() || CLOSED.load(Ordering::Acquire) != nth {
                return;
            }
            let its = app.clone();
            let _ = app.run_on_main_thread(move || {
                if let Some(shell) = its.try_state::<Shell>() {
                    let seen = crate::tray::seen(&its);
                    shell.with(|homes, now| homes.is_seen(seen, now));
                }
            });
        }
    });
}

/// Puts the application's window out of its person's sight, who closed it.
pub fn hides(turn: &Turn<'_>) {
    let app = turn.app();
    #[cfg(not(target_os = "macos"))]
    looks_after(app);
    IS_CLOSED.store(true, Ordering::Release);
    whose::is_now(turn, |_| Keyboard::Elsewhere);
    attends(app, false);
    let Some(main) = app.get_webview_window(MAIN) else {
        return;
    };
    // One that has the whole screen leaves that first.
    #[cfg(target_os = "macos")]
    if let Ok(main) = main.ns_window() {
        prism_platform::hides(main);
    }
    #[cfg(not(target_os = "macos"))]
    let _ = main.hide();
    is_on_screen(&main, false);
}

/// Tells the page of the application's window whether it `is` on a screen: it
/// draws then, and counts as one that is looked at. The other two systems tell it
/// by themselves.
fn is_on_screen(main: &tauri::WebviewWindow, is: bool) {
    #[cfg(windows)]
    let _ = match is {
        true => main.as_ref().show(),
        false => main.as_ref().hide(),
    };
    #[cfg(not(windows))]
    let _ = (main, is);
}

/// Has it be seen again (`sees`).
pub fn shows_again(turn: &Turn<'_>) {
    let app = turn.app();
    if !IS_CLOSED.swap(false, Ordering::AcqRel) {
        return;
    }
    let Some(main) = app.get_webview_window(MAIN) else {
        return;
    };
    let sees = sees(Happens {
        app: App::Closed,
        asks: asks(app),
        came: Came::Back,
        is_here: is_here(),
        has_front: has_front_again(),
    });
    #[cfg(target_os = "macos")]
    prism_platform::hides_no_more();
    is_on_screen(&main, true);
    // In this turn, as it may be put away in the same.
    #[cfg(target_os = "linux")]
    if let Ok(window) = main.gtk_window() {
        use gtk::prelude::{GtkWindowExt as _, WidgetExt as _};
        window.set_focus_on_map(sees.app == Stands::Shown);
        window.show_all();
    }
    if sees.app == Stands::PutAway {
        puts_away(&main);
    } else {
        #[cfg(not(target_os = "linux"))]
        let _ = main.show();
    }
    IS_NEW.store(sees.app == Stands::Shown, Ordering::Release);
    #[cfg(target_os = "linux")]
    COMES_BACK.store(
        sees.app == Stands::Shown && crate::press::is_wayland(),
        Ordering::Release,
    );
    if sees.app == Stands::Shown {
        to_the_front(turn, &main);
    } else {
        let _ = main.request_user_attention(Some(UserAttentionType::Informational));
    }
}

/// Has a window that nobody came for be there put away. On Wayland that is in the
/// turn in which it is shown: it has the front with its first picture.
fn puts_away(window: &tauri::WebviewWindow) {
    // The framework has one that was made without the keyboard take none before its
    // first picture, which this one has as its person comes.
    #[cfg(target_os = "linux")]
    if let Ok(window) = window.gtk_window() {
        use gtk::prelude::{GtkWindowExt as _, WidgetExt as _};
        window.set_accept_focus(true);
        window.show_all();
        window.iconify();
    }
    // Windows does it first, which leaves the keyboard where it is. The framework
    // finds the window so then, and only takes note of it.
    #[cfg(windows)]
    if let Ok(its) = window.hwnd() {
        prism_platform::shows_put_away(its);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = window.minimize();
    #[cfg(windows)]
    let _ = window.show();
}

/// Whether its person closed the application's window, and the app goes on.
pub(crate) fn is_closed() -> bool {
    IS_CLOSED.load(Ordering::Acquire)
}

/// Has whoever quits in a Mac's Dock told first what goes with that, as whoever
/// closes the window is.
#[cfg(target_os = "macos")]
pub(crate) fn hears_the_dock(app: &AppHandle) {
    static APP: OnceLock<AppHandle> = OnceLock::new();
    extern "C" fn ends() -> bool {
        let app = APP.get().expect("it is asked once it is there");
        !app.state::<Shell>().quits(By::Desktop(None))
    }
    let _ = APP.set(app.clone());
    prism_platform::quits(ends);
}

/// The windows that were made so far. Each is known by which of them it was: the next
/// of its label is another, and what the one before said may have waited until then.
static MADE: AtomicUsize = AtomicUsize::new(0);
/// The last of the application's, and of those that ask.
static LAST: [AtomicUsize; 2] = [AtomicUsize::new(0), AtomicUsize::new(0)];

fn last_of(label: &str) -> &'static AtomicUsize {
    &LAST[usize::from(label == SYSTEM)]
}

/// The window of `label` that was the `nth` says that it has the keyboard, or has it
/// no more.
fn focused(turn: &Turn<'_>, (label, nth): (&'static str, usize), has: bool) {
    let app = turn.app();
    prism_platform::trace(&format!("focused {label} {nth} {has}"));
    let is_gone = app.get_webview_window(label).is_none();
    if is_gone || last_of(label).load(Ordering::Acquire) != nth {
        return;
    }
    let came = whose::is_now(turn, |it| it.told(label, has));
    if has {
        #[cfg(target_os = "linux")]
        COMES_BACK.fetch_and(label != MAIN, Ordering::AcqRel);
        WAS_HERE.store(true, Ordering::Release);
        whose::tells(app, |homes, now| homes.is_come(label == SYSTEM, now));
        crate::notice::asks_no_more();
        // It came to the application while CYFR asks, by a press on that
        // window or as another program's went: it is CYFR's already, and
        // goes on to the window that asks, where that is not about to go.
        if label == MAIN
            && !ASKS_NO_MORE.load(Ordering::Acquire)
            && let Some(asking) = app.get_webview_window(SYSTEM)
        {
            shows(turn, &asking);
            // Windows gives it to no window while it is at the application's.
            let is_from_it = matches!(came, Keyboard::In(SYSTEM) | Keyboard::Left(SYSTEM));
            let is_given_back =
                !cfg!(windows) && is_from_it && WAS_HANDED_ON.load(Ordering::Acquire);
            if !is_given_back {
                WAS_HANDED_ON.store(true, Ordering::Release);
                to_the_front(turn, &asking);
            }
        }
        #[cfg(target_os = "linux")]
        left_goes(turn);
    } else if came == Keyboard::In(label) {
        // What its person pressed before they left is for nothing that comes
        // once they are back.
        if label == MAIN {
            presses::takes();
        } else {
            whose::tells(app, Homes::is_left);
        }
        turns::decides(app);
    }
}

/// Windows is asked which of the two is in front, and what a window would have said is
/// done. The framework has only the engine's word there, which is of its page.
#[cfg(windows)]
fn asks_windows(turn: &Turn<'_>) {
    for (label, has) in whose::now().missed(in_front(turn.app())) {
        focused(turn, (label, last_of(label).load(Ordering::Acquire)), has);
    }
}

/// Has the host know at once whenever another program's window comes to the front.
#[cfg(windows)]
pub fn hears_the_front(app: &AppHandle) {
    let its = app.clone();
    if let Err(why) = prism_platform::goes_from_front(move || is_gone(&its)) {
        eprintln!("whether another program comes to the front is not told: {why}");
    }
}

/// The window that asks has the keyboard no more. The host is told at once, from
/// whichever thread it is that knows, as what their person pressed after that may be on
/// its way, and that thread does nothing else for it: it may be the one that hears of the
/// next.
fn is_left(app: &AppHandle) {
    prism_platform::trace("is left");
    // The wall's tries have windows and no host.
    if let Some(shell) = app.try_state::<Shell>() {
        shell.tells(Homes::is_left);
    }
}

/// Another program's window is in front, or was a moment ago. The thread that has the
/// windows finds anew who has the keyboard.
fn is_gone(app: &AppHandle) {
    is_left(app);
    turns::is_told(app, |turn| {
        if let Keyboard::In(label) = whose::now() {
            focused(turn, (label, last_of(label).load(Ordering::Acquire)), false);
        }
    });
}

/// Asks Windows whether another program's window is in front, as something is said in the
/// one that asks. No other system is asked off the thread that has the windows.
pub fn asks_who_is_in_front(app: &AppHandle) {
    if cfg!(windows) && prism_platform::is_another_in_front() {
        is_gone(app);
    }
}

/// Which of the two is in front, by Windows' own word.
#[cfg(windows)]
fn in_front(app: &AppHandle) -> Option<&'static str> {
    [SYSTEM, MAIN].into_iter().find(|label| {
        let window = app.get_webview_window(label);
        let window = window.and_then(|it| it.hwnd().ok());
        window.is_some_and(prism_platform::is_in_front)
    })
}

/// How long the page of a window in front may be without the keyboard. Where WebView2
/// takes it back by itself, it does so within a fifth of that.
#[cfg(windows)]
const TAKES_BACK: Duration = Duration::from_millis(100);

/// The engine says whether its page in the window of `label` `has` the keyboard. As a
/// screen reader presses, the page lets go of it for a moment, and now and then it is
/// left in a window of the engine's own, from where no key comes to the page. So the
/// page is given it back, where Windows says that its window is in front. That takes no
/// key from a menu of that window, which has them all for as long as it is open.
#[cfg(windows)]
fn page_focused(turn: &Turn<'_>, label: &'static str, has: bool) {
    prism_platform::trace(&format!("page focused {label} {has}"));
    /// How often each of the two engines said something.
    static SAID: [AtomicUsize; 2] = [AtomicUsize::new(0), AtomicUsize::new(0)];
    let said = &SAID[usize::from(label == SYSTEM)];
    let nth = said.fetch_add(1, Ordering::AcqRel) + 1;
    if has {
        return;
    }
    turns::later(turn.app(), Instant::now() + TAKES_BACK, move |turn| {
        if said.load(Ordering::Acquire) == nth
            && is_at(turn.app(), label)
            && let Some(window) = turn.app().get_webview_window(label)
        {
            let _ = tell(&window, |webview| {
                prism_platform::page_hears(&webview.controller())
            });
        }
    });
}

/// Whether a window has the front as it is shown, whatever it asks for: on Wayland
/// a desktop may give it to every new one.
fn has_front() -> bool {
    #[cfg(target_os = "linux")]
    let has = crate::press::is_wayland();
    #[cfg(not(target_os = "linux"))]
    let has = false;
    has
}

/// Whether one has it that was out of sight. Windows gives the keyboard to such a
/// one, whosever that is.
fn has_front_again() -> bool {
    has_front() || cfg!(windows)
}

/// Whether its person is here, by the keyboard.
fn is_here() -> bool {
    whose::now().is_here()
}

/// How the window of `label` stands for whoever may be at it. What CYFR asks is out
/// of sight with the application.
fn place(app: &AppHandle, label: &'static str) -> Place {
    let is_asking = label == SYSTEM;
    let goes = if is_asking { &ASKS_NO_MORE } else { &IS_GOING };
    let over = staying(app).filter(|_| is_asking);
    match app.get_webview_window(label) {
        None => Place::Gone,
        Some(_) if goes.load(Ordering::Acquire) => Place::Goes,
        Some(_) if if is_asking { waits(app) } else { is_closed() } => Place::Away,
        // Linux says later than the keyboard that a window is back.
        Some(_) if cfg!(target_os = "linux") && is_at(app, label) => Place::There,
        Some(window) if is_put_away(&window) || over.as_ref().is_some_and(is_put_away) => {
            Place::Away
        }
        Some(_) => Place::There,
    }
}

/// How the application's window stands.
fn stands(app: &AppHandle) -> App {
    match staying(app) {
        _ if is_closed() => App::Closed,
        None => App::Gone,
        // Linux says later than the keyboard that a window is back.
        Some(_) if is_at(app, MAIN) => App::Open,
        Some(main) if is_put_away(&main) || is_on_its_way(&main) => App::PutAway,
        Some(_) => App::Open,
    }
}

/// Whether the window that asks was made unseen, until its person comes. A Mac and
/// Windows have one out of sight by themselves as well, and show that again.
static WAITS: AtomicBool = AtomicBool::new(false);

/// Whether what the host asks waits so.
fn waits(app: &AppHandle) -> bool {
    asks(app) == Asks::New
}

/// How the window in which the host asks stands.
fn asks(app: &AppHandle) -> Asks {
    match app.get_webview_window(SYSTEM) {
        None => Asks::Nothing,
        Some(_) if WAITS.load(Ordering::Acquire) => Asks::New,
        Some(_) => Asks::Seen,
    }
}

/// What is theirs to see as `came` happens, with both windows as they are.
fn follows(app: &AppHandle, came: Came) -> Sees {
    sees(Happens {
        app: stands(app),
        asks: asks(app),
        came,
        is_here: is_here(),
        has_front: has_front(),
    })
}

/// Whether `window` is nowhere but in the taskbar or the Dock, or goes there. No
/// window of Wayland is told so.
fn is_put_away(window: &tauri::WebviewWindow) -> bool {
    #[cfg(target_os = "macos")]
    let is = (window.ns_window()).is_ok_and(|it| prism_platform::in_dock(it) == InDock::Yes);
    #[cfg(not(target_os = "macos"))]
    let is = matches!(window.is_minimized(), Ok(true));
    is
}

/// Whether the application's window `main` is on its way back, which takes a while:
/// out of a Mac's Dock, or to be seen again on Wayland.
fn is_on_its_way(main: &tauri::WebviewWindow) -> bool {
    #[cfg(target_os = "macos")]
    let is = (main.ns_window()).is_ok_and(|it| prism_platform::in_dock(it) == InDock::Leaves);
    #[cfg(target_os = "linux")]
    let is = {
        let _ = main;
        COMES_BACK.load(Ordering::Acquire)
    };
    #[cfg(windows)]
    let is = {
        let _ = main;
        false
    };
    is
}

/// Its person is here: what waited is shown.
fn shows(turn: &Turn<'_>, asking: &tauri::WebviewWindow) {
    let app = turn.app();
    if !WAITS.swap(false, Ordering::AcqRel) {
        return;
    }
    // The framework has one that was made without the keyboard take none before its
    // first picture.
    #[cfg(target_os = "linux")]
    if let Ok(window) = asking.gtk_window() {
        use gtk::prelude::{GtkWindowExt as _, WidgetExt as _};
        window.set_accept_focus(true);
        window.show_all();
    }
    #[cfg(target_os = "macos")]
    if let Ok(window) = asking.ns_window() {
        let below = staying(app).and_then(|main| main.ns_window().ok());
        prism_platform::shows_over(window, below);
    }
    #[cfg(windows)]
    {
        let _ = asking.show();
        if let Some(main) = staying(app) {
            let _ = main.set_enabled(false);
        }
    }
    names(app);
}

/// The application's window goes that stood without its page. Its person may have
/// come to it by a press, and hold the button down in it yet: that it is let go
/// of is told to that window alone. Without it the next press, on what CYFR asks,
/// would count as one of a second button, which no page takes for a press.
#[cfg(target_os = "linux")]
fn left_goes(turn: &Turn<'_>) {
    use gtk::glib::{ControlFlow, timeout_add_local};
    let app = turn.app().clone();
    let Some(main) = staying(&app).filter(|_| IS_LEFT.load(Ordering::Acquire)) else {
        return;
    };
    lets_go(turn, MAIN);
    timeout_add_local(HOLDS, move || {
        if crate::press::is_held(&main) {
            return ControlFlow::Continue;
        }
        let main = main.clone();
        then(&app, move |_| {
            let _ = main.destroy();
        });
        ControlFlow::Break
    });
}

/// How often it is asked whether they hold it still. The press comes with the
/// keyboard, and is there by the first time.
#[cfg(target_os = "linux")]
const HOLDS: Duration = Duration::from_millis(50);

/// Has a window go. The application's stays where it would take another in its
/// place that comes before its person: its page ends at once, with all that was
/// on it, and the window goes as they come to CYFR.
pub fn goes(turn: &Turn<'_>, window: &tauri::Window) -> tauri::Result<()> {
    #[cfg(target_os = "linux")]
    if window.label() == MAIN && has_front() && !is_here() && !is_closed() {
        return leaves(window);
    }
    destroys(turn, window)
}

fn destroys(turn: &Turn<'_>, window: &tauri::Window) -> tauri::Result<()> {
    lets_go(turn, window.label());
    window.destroy()
}

#[cfg(target_os = "linux")]
fn leaves(window: &tauri::Window) -> tauri::Result<()> {
    use gtk::prelude::{
        BoxExt as _, Cast as _, ContainerExt as _, GtkWindowExt as _, WidgetExt as _,
        WindowGroupExt as _,
    };
    // A page that ended by itself before its window was left says so later.
    if IS_LEFT.swap(true, Ordering::AcqRel) {
        return Ok(());
    }
    let app = window.app_handle();
    let says = gtk::Label::new(Some(LEFT));
    window.default_vbox()?.pack_start(&says, true, true, 0);
    says.show();
    if let Some(main) = app.get_webview_window(MAIN) {
        main.with_webview(|webview| {
            // A page ends with the window it is in: with one of its own, that
            // nobody sees.
            let webview = webview.inner();
            let its = gtk::Window::new(gtk::WindowType::Toplevel);
            if let Some(Ok(within)) = webview.parent().map(|it| it.downcast::<gtk::Container>()) {
                within.remove(&webview);
            }
            its.add(&webview);
            // Else it does not close while the window that asks is there.
            gtk::WindowGroup::new().add_window(&its);
            its.realize();
            its.close();
        })?;
    }
    calls_by(app, sees::Calls::Window);
    Ok(())
}

/// The host calls its person for something, or for nothing any more: each time
/// anew, whether or not its window is there already. Whoever is at another program
/// is told by a notice, unless they want none. Where no button in a taskbar could
/// call them, as on Wayland or while the app is closed, they are told whatever they
/// want. Where the system shows no notice, the picture of a closed one has its dot
/// all the same, and the window does not come back for it.
pub(crate) fn calls(turn: &Turn<'_>, what: Option<Calls>) {
    let app = turn.app();
    // That they are signed in, or let in, waits for nobody.
    let waits = matches!(what, Some(Calls::Card | Calls::Word | Calls::SignedOut));
    crate::tray::asks(app, waits);
    let Some(what) = what else {
        return crate::notice::asks_no_more();
    };
    let Some(by) = follows(app, Came::Asked).calls else {
        return;
    };
    if by == sees::Calls::Picture || has_front() || crate::menu::tells(app) {
        crate::notice::asks(what);
    }
    if waits {
        calls_by(app, by);
    }
}

/// The desktop shows no notice of what is asked: the window says so.
#[cfg(target_os = "linux")]
pub(crate) fn is_not_told(turn: &Turn<'_>) {
    if let Some(by) = follows(turn.app(), Came::Asked).calls {
        calls_by(turn.app(), by);
    }
}

/// Calls its person beside a notice. The picture in the panel or beside the clock
/// has its dot already (`tray::asks`). A Mac's Dock calls for a window that is out
/// of sight too, and the title of one is marked that something waits behind. Where
/// there is no application, the window that asks calls itself.
fn calls_by(app: &AppHandle, by: sees::Calls) {
    names(app);
    let Some(main) = [MAIN, SYSTEM]
        .iter()
        .find_map(|it| app.get_webview_window(it))
    else {
        return;
    };
    if by == sees::Calls::Picture && !cfg!(target_os = "macos") {
        return;
    }
    #[cfg(target_os = "linux")]
    if !crate::notice::is_enough()
        && let Ok(main) = main.gtk_window()
    {
        crate::press::front(&main, None);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = main.request_user_attention(Some(UserAttentionType::Informational));
}

/// The room that is left for the bar a desktop draws over a window, which
/// nobody tells before the window is there.
const FRAME: f64 = 48.0;

/// What the window is called in which CYFR asks.
const TITLE: &str = "CYFR";

/// What the application's window is called, by the host's word.
static TITLED: Mutex<String> = Mutex::new(String::new());

/// What it says in its title now. A mark before that says that something is
/// there that the person has not seen, or waits for them, and no more, since it
/// stands where others see it.
fn title(app: &AppHandle) -> String {
    let is_marked = [&IS_UNREAD, &IS_LEFT]
        .iter()
        .any(|it| it.load(Ordering::Acquire));
    let mark = if is_marked || waits(app) { "• " } else { "" };
    format!("{mark}{}", held(&TITLED))
}

/// Both WebViews reach no network: the documents and the port to the host are
/// the program's own schemes. All else of WebKitGTK's goes by a proxy where
/// nobody listens: at that port only what root starts could. On a Mac
/// `prism_platform::refuse` says the same.
#[cfg(target_os = "linux")]
const NOWHERE: &str = "http://127.0.0.1:9";
/// What WebView2 is started with: what the framework gives it where it is
/// given nothing else, and that it finds no host. It sends the request of a
/// navigation before it asks whether there may be one, and a request that is
/// sent has said what its address says.
#[cfg(windows)]
const ENGINE: &str = "--disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection \
     --host-resolver-rules=\"MAP * ~NOTFOUND\"";

/// Where each WebView is told that its data is, one folder for each
/// generation. On Windows that is its own store and browser process, which a
/// private WebView shares with any other of the same folder. On Linux it is
/// what the framework makes beside the private context, with salts and empty
/// stores in it and never a document.
#[cfg(any(target_os = "linux", windows))]
fn contexts(app: &AppHandle) -> tauri::Result<std::path::PathBuf> {
    Ok(app.path().app_cache_dir()?.join("contexts"))
}

/// Removes what a process before this one left, before there is a window. What
/// the engines put there is made by them, in a folder that is its person's
/// alone.
pub(crate) fn clear(app: &AppHandle) {
    #[cfg(any(target_os = "linux", windows))]
    if let Ok(contexts) = contexts(app) {
        // Where there is none, nothing was left.
        let _ = std::fs::remove_dir_all(&contexts);
        if let Some(Err(why)) = contexts.parent().map(prism_platform::own::folder) {
            eprintln!("the engines' folder could not be made: {why}");
        }
    }
    #[cfg(not(any(target_os = "linux", windows)))]
    let _ = app;
}

/// Makes the window of `label`, and tells its WebView which it is: `made` is
/// kept in that instance alone.
pub fn make<R: Resource>(
    turn: &Turn<'_>,
    label: &'static str,
    generation: u64,
    made: R,
) -> tauri::Result<()> {
    let app = turn.app();
    #[cfg(target_os = "macos")]
    prism_platform::hears_of_the_dock();
    // Before there is anything to lie over: it takes the engine a while to make
    // a window, and `arrange` comes after that.
    #[cfg(windows)]
    if label == SYSTEM {
        hold(app, true)?;
    }
    let document = document_of(label).unwrap_or_default();
    let mut window = WebviewWindowBuilder::new(app, label, WebviewUrl::App(document.into()))
        .title(TITLE)
        .incognito(true)
        .devtools(false)
        .general_autofill_enabled(false)
        .disable_drag_drop_handler()
        .initialization_script_for_all_frames(DOCUMENT_START)
        .on_navigation(move |url| is_embedded(label, url.as_str()))
        .on_new_window(|_, _| NewWindowResponse::Deny)
        .on_download(|_, _| false)
        // Else WebView2 asks the person itself, beside the system surface, and
        // WebKit on a Mac asks nobody and grants.
        .on_permission_request(|_, _| PermissionResponse::Deny);
    // The framework gives the program's scheme to one context for each folder
    // it is told, and on Linux a private WebView has a context of its own. So
    // with one folder for them all only the first would load.
    #[cfg(any(target_os = "linux", windows))]
    {
        let name = format!("{label}-{generation}");
        window = window.data_directory(contexts(app)?.join(name));
    }
    #[cfg(not(any(target_os = "linux", windows)))]
    let _ = generation;
    #[cfg(windows)]
    {
        window = window.additional_browser_args(ENGINE);
    }
    #[cfg(target_os = "linux")]
    {
        window = window.proxy_url(NOWHERE.parse().expect("it is an address"));
    }
    // A Mac has the program's menu whatever window there is. Elsewhere a
    // menu is a window's, and the application's has it.
    #[cfg(not(target_os = "macos"))]
    if label == MAIN {
        window = window.menu(crate::menu::bar(app)?);
    }
    let is_asking = label == SYSTEM;
    let over = staying(app).filter(|_| is_asking);
    // The first windows of a program that nobody pressed for open as the desktop
    // has it.
    let has_front = has_front() && WAS_HERE.load(Ordering::Acquire);
    let is_here = is_here();
    let happens = match is_asking {
        true => Happens {
            app: stands(app),
            asks: Asks::New,
            came: Came::Asked,
            is_here,
            has_front,
        },
        false => Happens {
            // One that stands for a window that was put away is put away.
            app: match WAS_PUT_AWAY.swap(false, Ordering::AcqRel) {
                true => App::PutAway,
                false => App::Gone,
            },
            asks: asks(app),
            came: Came::Back,
            is_here,
            has_front,
        },
    };
    let sees = sees(happens);
    // One whose person closed the app is out of their sight.
    let is_closed = !is_asking && is_closed();
    let stands = match is_asking {
        true => sees.asks,
        false if is_closed => Stands::Unseen,
        false => sees.app,
    };
    // To give a window the focus as it is made, the framework presses a key on
    // Windows where that is refused.
    window = window.focused(stands == Stands::Shown && !cfg!(windows));
    window = window.visible(stands != Stands::Unseen);
    if label == MAIN {
        IS_NEW.store(stands == Stands::Shown, Ordering::Release);
        #[cfg(target_os = "linux")]
        COMES_BACK.store(false, Ordering::Release);
        IS_GOING.store(false, Ordering::Release);
        IS_LEFT.store(false, Ordering::Release);
        IS_UNREAD.store(false, Ordering::Release);
        window = window.title(title(app));
    }
    if label == SYSTEM {
        ASKS_NO_MORE.store(false, Ordering::Release);
        WAITS.store(stands == Stands::Unseen, Ordering::Release);
        WAS_HANDED_ON.store(false, Ordering::Release);
        // No higher than its screen has room for, with the bar a desktop
        // draws over it: what it shows scrolls then, with its answers in
        // sight.
        window = window
            .inner_size(520.0, 640.0)
            .prevent_overflow_with_margin(tauri::LogicalSize::new(0.0, FRAME))
            .resizable(false);
        // A Mac shows a window as it is tied to another: one that waits is tied as its
        // person comes (`shows`).
        let is_tied_later = cfg!(target_os = "macos") && stands == Stands::Unseen;
        if let Some(main) = over.filter(|_| !is_tied_later) {
            window = window.parent(&main)?;
        }
    } else {
        // At first all of the application side by side, the bar over the board
        // in one line, or as much of that as there is room for. And never so
        // little that anything of its strip is cut off.
        window = window
            .inner_size(1280.0, 800.0)
            .min_inner_size(400.0, 640.0)
            .prevent_overflow();
    }
    let window = window.center().build()?;
    if stands == Stands::PutAway {
        puts_away(&window);
    }
    window.resources_table().add(made);
    // Its page has the keyboard as soon as its person comes to the window, and
    // takes their first press. The framework sees to that where a window is
    // made with the focus, and on Windows for every one.
    #[cfg(not(windows))]
    let _ = (stands != Stands::Shown).then(|| window.as_ref().set_focus());
    // Whose the keyboard is, each window says by itself, wherever it was made.
    let its = app.clone();
    let nth = MADE.fetch_add(1, Ordering::AcqRel) + 1;
    last_of(label).store(nth, Ordering::Release);
    window.on_window_event(move |event| {
        if let WindowEvent::Focused(has) = event {
            let has = *has;
            #[cfg(windows)]
            turns::is_told(&its, move |turn| page_focused(turn, label, has));
            #[cfg(not(windows))]
            {
                let is_last = last_of(label).load(Ordering::Acquire) == nth;
                if label == SYSTEM && is_last && !has {
                    is_left(&its);
                }
                turns::is_told(&its, move |turn| focused(turn, (label, nth), has));
            }
        }
    });
    // Windows is done with the one and the other by the turn after that. It may be in
    // front already.
    #[cfg(windows)]
    {
        turns::decides(app);
        let (its, of) = (app.clone(), window.hwnd()?);
        if let Err(why) = prism_platform::changes_front(of, move || turns::decides(&its)) {
            eprintln!("whether the {label} window comes to the front is not told: {why}");
        }
    }
    // Where none is seen, the list of homes comes in the place of the menu at the
    // name.
    if label == MAIN
        && let Err(why) = presses::sees(&window)
    {
        eprintln!("what is pressed in the application's window is not seen: {why}");
    }
    let is_told = refuse::every_window(&window);
    #[cfg(not(target_os = "macos"))]
    let is_told = is_told.and_then(|()| dying(&window));
    #[cfg(target_os = "linux")]
    let is_told = is_told.and_then(|()| match label {
        SYSTEM => covering(app, &window),
        _ => Ok(()),
    });
    if is_told.is_err() {
        // None stays open whose engine does as a page says.
        let _ = destroys(turn, &window.as_ref().window());
    } else if is_closed {
        // Nobody is called to what they do not see.
        is_on_screen(&window, false);
    } else if stands == Stands::Shown {
        #[cfg(windows)]
        to_the_front(turn, &window);
    } else if stands == Stands::Unseen {
        if let Some(by) = sees.calls {
            calls_by(app, by);
        }
    } else if sees.calls.is_some() {
        let _ = window.request_user_attention(Some(UserAttentionType::Informational));
    }
    is_told
}

/// What happened to the window of `label`, from the moment it is there: its
/// person may close it before its page is.
pub(crate) fn happened(app: &AppHandle, label: &str, event: &WindowEvent) {
    let shell = app.state::<Shell>();
    match event {
        // By now the window's label is free for the next.
        WindowEvent::Destroyed => shell.destroyed(label),
        // What its person typed goes with the host's window, and they were not
        // told so: it stays, and says that first. It stays too while the key is
        // held down yet that had it come.
        WindowEvent::CloseRequested { api, .. } if label == SYSTEM && shell.leaves(label) => {
            api.prevent_close();
        }
        // Closing the application's window has the app go on without one, or
        // quits. So does closing the host's where there is no other; over the
        // application it only puts off what is asked.
        WindowEvent::CloseRequested { api, .. }
            if label == MAIN || app.get_webview_window(MAIN).is_none() =>
        {
            if at_once(app, |turn| stays_open(turn, &shell, label)) {
                api.prevent_close();
            }
        }
        // The host is told of that: a window that goes by itself puts off
        // nothing.
        WindowEvent::CloseRequested { .. } => {
            at_once(app, |turn| lets_go(turn, label));
            shell.dismissed(label);
        }
        WindowEvent::Focused(true) if label == MAIN && shell.has(MAIN) => {
            shell.with(|homes, now| homes.wake(now));
        }
        // Who has the keyboard is told in a turn (`focused`).
        WindowEvent::Moved(_)
        | WindowEvent::Resized(_)
        | WindowEvent::ScaleFactorChanged { .. }
            if label == SYSTEM =>
        {
            prism_platform::trace(&format!("disturbed {event:?}"));
            disturbed(&shell);
        }
        _ => {}
    }
}

/// The process of a page ended by itself, or never began. Its window goes: it
/// would stand there empty, and the host would not know.
pub(crate) fn ended(window: &tauri::Window) {
    eprintln!("the page of the {} window ended by itself", window.label());
    let its = window.clone();
    then(window.app_handle(), move |turn| {
        let is_put_away = its.is_minimized().unwrap_or(false);
        let _ = goes(turn, &its);
        if its.label() == MAIN && !IS_LEFT.load(Ordering::Acquire) {
            WAS_PUT_AWAY.store(is_put_away, Ordering::Release);
        }
    });
}

/// Hears of that where the framework does not tell it.
#[cfg(target_os = "linux")]
fn dying(window: &tauri::WebviewWindow) -> tauri::Result<()> {
    use gtk::prelude::ObjectExt as _;
    let its = window.as_ref().window();
    window.with_webview(move |webview| {
        let webview = webview.inner();
        webview.connect_local("web-process-terminated", false, move |_| {
            ended(&its);
            None
        });
    })
}

#[cfg(windows)]
fn dying(window: &tauri::WebviewWindow) -> tauri::Result<()> {
    let its = window.as_ref().window();
    tell(window, move |webview| {
        prism_platform::page_ends(&webview.controller(), move || ended(&its))
    })
}

/// Has the application's page given no leave for a menu, for as long as the host
/// `asks`.
#[cfg(windows)]
fn hold(app: &AppHandle, asks: bool) -> tauri::Result<()> {
    match app.get_webview_window(MAIN).filter(|_| asks) {
        Some(main) => tell(&main, |webview| {
            prism_platform::hold(Some(&webview.controller()))
        }),
        None => Ok(prism_platform::hold(None)?),
    }
}

/// Has `does` done to the engine of a window, and says how it went. Here, on
/// the thread that made it, that is before this returns.
#[cfg(windows)]
pub(crate) fn tell(
    window: &tauri::WebviewWindow,
    does: impl FnOnce(PlatformWebview) -> std::io::Result<()> + Send + 'static,
) -> tauri::Result<()> {
    let (tells, told) = std::sync::mpsc::channel();
    window.with_webview(move |webview| {
        let _ = tells.send(does(webview));
    })?;
    Ok(told.try_recv().map_err(std::io::Error::other)??)
}

fn disturbed(shell: &Shell) {
    shell.with(Homes::system_disturbed);
}

/// What the framework does not tell: that the system window came to be
/// covered or uncovered, was minimized or came back. Not every compositor
/// says so. Losing the focus, which it does tell, is what covering a window
/// by another program's most often comes with.
#[cfg(target_os = "linux")]
fn covering(app: &AppHandle, window: &tauri::WebviewWindow) -> tauri::Result<()> {
    use gtk::prelude::{ObjectExt as _, ToValue as _, WidgetExtManual as _};
    let window = window.gtk_window()?;
    window.add_events(gtk::gdk::EventMask::VISIBILITY_NOTIFY_MASK);
    for signal in ["visibility-notify-event", "window-state-event"] {
        let app = app.clone();
        window.connect_local(signal, false, move |_| {
            if let Some(shell) = app.try_state::<Shell>() {
                disturbed(&shell);
            }
            // It is for whoever else hears it too.
            Some(false.to_value())
        });
    }
    popups::keeps_closed(&window);
    Ok(())
}

/// The application says whether something is `unread`.
pub(crate) fn marks(app: &AppHandle, unread: bool) {
    IS_UNREAD.store(unread, Ordering::Release);
    names(app);
}

/// The application's window is called `title` from now.
pub(crate) fn titled(app: &AppHandle, title: String) {
    if std::mem::replace(&mut *held(&TITLED), title.clone()) != title {
        names(app);
    }
}

/// Has the application's window say its title as it is now.
fn names(app: &AppHandle) {
    if let Some(main) = app.get_webview_window(MAIN) {
        let _ = main.set_title(&title(app));
    }
}

/// Where its person presses.
pub enum By {
    /// At the desktop, or in a Mac's menu bar, which is of no window. Not every
    /// desktop hands on that press.
    Desktop(Option<String>),
    /// In the menu of the application's window.
    Window,
}

/// Its person opens the app: by a notice of its, by its picture or in a menu of that,
/// or in the Dock. Not every desktop hands on that `press`. The wall's tries have
/// windows and no host.
pub fn comes(app: &AppHandle, press: Option<String>) {
    let by = By::Desktop(press);
    if let Some(shell) = app.try_state::<Shell>() {
        shell.pressed(by, |homes, now| (true, homes.reopens(now)));
        return;
    }
    then(app, pressed);
    then(app, shows_again);
    then(app, |turn| brings(turn, by));
}

/// Whether whoever comes with `press` pressed for it. On Linux a start may come
/// with no press of anybody's, and elsewhere none says so.
pub(crate) fn is_pressed(press: Option<&str>) -> bool {
    press.is_some() || cfg!(not(target_os = "linux"))
}

/// The app is started, and nobody pressed for that: it only calls.
pub(crate) fn calls_back(turn: &Turn<'_>) {
    if let Some(by) = follows(turn.app(), Came::Back).calls {
        calls_by(turn.app(), by);
    }
}

/// Has its person see both windows by their press: the application, and before it
/// what the host asks, where it asks. It comes once that leads to no more windows,
/// and the last of them has the press, which a desktop takes once. No system is made
/// to where nobody pressed.
pub fn brings(turn: &Turn<'_>, by: By) {
    let app = turn.app();
    if follows(app, Came::Pressed).front.is_none() {
        return;
    }
    #[cfg(target_os = "linux")]
    let (press, were_at_one) = match by {
        By::Desktop(press) => (press, WERE_AT_ONE.load(Ordering::Acquire)),
        By::Window => (None, true),
    };
    #[cfg(target_os = "linux")]
    let is_before_them = were_at_one || IS_NEW.load(Ordering::Acquire);
    // No window of the app's may have heard of the press.
    #[cfg(target_os = "linux")]
    let press = press.or_else(crate::press::now);
    // A Mac takes a while to bring the application back, and so does Wayland to show it
    // again. It has the keyboard once it is there, and what waited comes then
    // (`focused`).
    let is_put_away = cfg!(target_os = "macos") && stands(app) == App::PutAway;
    let is_on_its_way = is_put_away || staying(app).as_ref().is_some_and(is_on_its_way);
    let (main, asking) = (staying(app), app.get_webview_window(SYSTEM));
    [&main, &asking].into_iter().flatten().for_each(comes_back);
    #[cfg(target_os = "linux")]
    if press.is_none() && has_front() && !is_before_them {
        comes_anew(main.as_ref(), asking.as_ref());
    }
    if let Some(asking) = asking.as_ref().filter(|_| !is_on_its_way) {
        shows(turn, asking);
    }
    #[cfg(target_os = "linux")]
    if let Some(Ok(window)) = comes_first(main, asking).map(|it| it.gtk_window()) {
        crate::press::front(&window, press.as_deref());
    }
    // A window on its way has the keyboard only where the program is in front.
    #[cfg(target_os = "macos")]
    prism_platform::comes_forward();
    // To Windows the start that was pressed for handed on its right to the front. What
    // waits has it once the application is there.
    #[cfg(not(target_os = "linux"))]
    if let Some(window) = asking.or(main).filter(|_| !(is_on_its_way && waits(app))) {
        to_the_front(turn, &window);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = by;
}

/// Shows both windows as new ones. Wayland brings back none that was put away but
/// by a press that the desktop handed on, and has a new one before its person. One
/// that is new since the press is there already.
#[cfg(target_os = "linux")]
fn comes_anew(main: Option<&tauri::WebviewWindow>, asking: Option<&tauri::WebviewWindow>) {
    use gtk::prelude::WidgetExt as _;
    for window in [asking, main].into_iter().flatten() {
        if let Ok(window) = window.gtk_window() {
            window.hide();
        }
    }
    if let Some(Ok(main)) = main.map(tauri::WebviewWindow::gtk_window) {
        main.show_all();
    }
    WAITS.store(asking.is_some(), Ordering::Release);
}

/// Brings `window` back from where it was put away. On Linux that is in this same
/// turn: the framework does it after what is done to the next.
fn comes_back(window: &tauri::WebviewWindow) {
    #[cfg(target_os = "linux")]
    if let Ok(window) = window.gtk_window() {
        use gtk::prelude::GtkWindowExt as _;
        window.deiconify();
    }
    #[cfg(not(target_os = "linux"))]
    let _ = window.unminimize();
}

/// Which of the two takes the press. On Wayland nothing else brings back a window
/// that was put away, and the application's has what asks come with it. One that
/// stands there without its page is about to go.
#[cfg(target_os = "linux")]
fn comes_first(
    main: Option<tauri::WebviewWindow>,
    asking: Option<tauri::WebviewWindow>,
) -> Option<tauri::WebviewWindow> {
    if crate::press::is_wayland() && !IS_LEFT.load(Ordering::Acquire) {
        main.or(asking)
    } else {
        asking.or(main)
    }
}

/// Gives `window` the keyboard, on Windows where that lets this program. Whoever was
/// here as the turn began may have gone since: it takes the engine a while to make a
/// window, and a system gives the front to a program that has not heard of it. So
/// Windows or the X server is asked, and whoever went is called, as one is who was on
/// their way and did not come.
fn to_the_front(turn: &Turn<'_>, window: &tauri::WebviewWindow) {
    if let Keyboard::In(label) = whose::now()
        && prism_platform::is_another_in_front()
    {
        focused(turn, (label, last_of(label).load(Ordering::Acquire)), false);
        whose::is_now(turn, |_| Keyboard::Coming(Instant::now()));
        return whose::settles(turn);
    }
    #[cfg(windows)]
    if let Ok(window) = window.hwnd() {
        prism_platform::front(window);
    }
    #[cfg(not(windows))]
    let _ = window.set_focus();
}

/// The application's window, where there is one and it is not about to go.
fn staying(app: &AppHandle) -> Option<tauri::WebviewWindow> {
    app.get_webview_window(MAIN)
        .filter(|_| !IS_GOING.load(Ordering::Acquire))
}

/// The window of `label` is about to go.
///
/// Where it is the application's, what CYFR asks stands by itself from now, and
/// is seen where it waited behind that. Else nothing would be left of CYFR to
/// come to: Windows, a Mac, and GNOME on Wayland each take a window away with the
/// one it belongs to, and only Windows says so.
///
/// Where it is the one that asks, the application takes presses again before
/// that: Windows puts another program's window in front as one goes that was over
/// a disabled window, and the next press would be that program's.
fn lets_go(turn: &Turn<'_>, label: &str) {
    let app = turn.app();
    if label == MAIN {
        IS_GOING.store(true, Ordering::Release);
        if let Some(asking) = app.get_webview_window(SYSTEM) {
            let main = app.get_webview_window(MAIN);
            stands_alone(turn, &asking, main.as_ref().is_some_and(is_put_away));
        }
        return;
    }
    ASKS_NO_MORE.store(true, Ordering::Release);
    #[cfg(windows)]
    if let Some(main) = app.get_webview_window(MAIN) {
        let _ = main.set_enabled(true);
    }
}

/// The window that asks belongs to the application's no more, which `was_away` or
/// not. Where it was out of sight with that, it is now as one is that is asked with
/// no application there.
fn stands_alone(turn: &Turn<'_>, asking: &tauri::WebviewWindow, was_away: bool) {
    let is_unseen = matches!(asking.is_visible(), Ok(false));
    #[cfg(target_os = "linux")]
    if let Ok(window) = asking.gtk_window() {
        use gtk::prelude::GtkWindowExt as _;
        window.set_modal(false);
    }
    #[cfg(target_os = "macos")]
    if let Ok(window) = asking.ns_window() {
        prism_platform::stands_alone(window);
    }
    // One that another owned is not in the taskbar.
    #[cfg(windows)]
    if let Ok(window) = asking.hwnd() {
        prism_platform::stands_alone(window);
        let _ = asking.set_skip_taskbar(false);
    }
    if !is_unseen || is_closed() {
        return;
    }
    let sees = sees(Happens {
        app: App::Gone,
        asks: Asks::New,
        came: Came::Asked,
        is_here: is_here(),
        has_front: was_away || has_front_again(),
    });
    match sees.asks {
        Stands::Shown => return shows(turn, asking),
        Stands::PutAway => puts_away(asking),
        _ => {
            #[cfg(target_os = "linux")]
            if let Ok(window) = asking.gtk_window() {
                use gtk::prelude::WidgetExt as _;
                window.show_all();
            }
            #[cfg(not(target_os = "linux"))]
            let _ = asking.show();
        }
    }
    WAITS.store(false, Ordering::Release);
}

/// While the host asks, the application takes no pointer and no key, for just as
/// long as there is a system window, whichever of the two was made first.
///
/// Each system has its own way. Windows disables a window. On Linux the system
/// window is modal to the program: GTK ends the program where a window is
/// disabled while its page has one open to choose a day in. On macOS the
/// framework disables a window by a sheet, which lies over the system window
/// too and takes its presses, so every window but the system's is held. What
/// the application has open beside its window, a list or a menu, goes on each.
pub fn arrange(turn: &Turn<'_>) {
    let app = turn.app();
    names(app);
    crate::notice::arranged(app);
    let system = app.get_webview_window(SYSTEM);
    let main = staying(app);
    #[cfg(windows)]
    let _ = hold(app, system.is_some());
    #[cfg(target_os = "macos")]
    prism_platform::hold(system.as_ref().and_then(|it| it.ns_window().ok()));
    #[cfg(target_os = "linux")]
    if let Some(asking) = system.as_ref().and_then(|it| it.gtk_window().ok()) {
        use gtk::prelude::GtkWindowExt as _;
        popups::close(&asking);
        asking.set_modal(main.is_some());
    }
    let Some(main) = main else {
        #[cfg(target_os = "linux")]
        crate::menu::at::goes(app);
        return;
    };
    // The taskbar passes over a window that takes nothing, and leaves the keyboard
    // with no window of CYFR's. While what is asked waits, its person comes by the
    // application's.
    #[cfg(windows)]
    let _ = main.set_enabled(system.is_none() || waits(app));
    if is_closed() {
        return;
    }
    // The keyboard goes from one of CYFR's windows to the other: what asks
    // has it where the application had it, and the application where what
    // asked had it as it went.
    match (system, whose::now()) {
        (Some(system), Keyboard::In(MAIN)) if !waits(app) => to_the_front(turn, &system),
        (None, Keyboard::Ours | Keyboard::Coming(_)) => to_the_front(turn, &main),
        _ => {}
    }
}
