// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The two windows. Each holds one WebView of its own label, made for one
//! embedded document that it never leaves, and keeps nothing: its store is
//! made with it and goes with it.

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

use prism_host::commands::{DOCUMENT_START, MAIN, SYSTEM, document_of, is_embedded};
use tauri::webview::NewWindowResponse;
use tauri::{
    AppHandle, Manager as _, Resource, UserAttentionType, WebviewUrl, WebviewWindowBuilder,
    WindowEvent,
};

use crate::Shell;
use crate::shell::held;

/// Where the keyboard is, by what CYFR's own windows tell: each says when it
/// has it and when it has it no more, and none says where it went then.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Keyboard {
    /// With another program, or with nobody.
    Elsewhere,
    /// The window of this label has it.
    In(&'static str),
    /// The window of this label had it a moment ago. Its person went to
    /// another program, or the window goes, which it may say first.
    Left(&'static str),
    /// CYFR's to take: a window of its own had it as it went, or the program
    /// was started by its person.
    Ours,
}

/// CYFR takes the keyboard from no other program, and this is the one place
/// that says whose it is: a window is made with the focus, and is given it,
/// only where it is not `Elsewhere`.
static KEYBOARD: Mutex<Keyboard> = Mutex::new(Keyboard::Ours);

/// Whether the keyboard was handed on to the window that asks since it came
/// to CYFR, or since that window was made. A desktop that gives it straight
/// back to the application is not answered by handing it on again.
static WAS_HANDED_ON: AtomicBool = AtomicBool::new(false);

/// Whether the application's window was put away as its page ended by
/// itself: the one made in its place does not come up by itself either.
static WAS_PUT_AWAY: AtomicBool = AtomicBool::new(false);

/// The program was started by nobody's press: its person is elsewhere.
#[cfg(target_os = "linux")]
pub(crate) fn starts_unasked() {
    *held(&KEYBOARD) = Keyboard::Elsewhere;
}

/// Whose the keyboard is now. A window that had it and is not there had it
/// as it went, however it went.
fn keyboard(app: &AppHandle) -> Keyboard {
    let mut keyboard = held(&KEYBOARD);
    if let Keyboard::In(label) | Keyboard::Left(label) = *keyboard
        && app.get_webview_window(label).is_none()
    {
        *keyboard = Keyboard::Ours;
    }
    *keyboard
}

/// The window of `label` says that it has the keyboard, or has it no more.
fn focused(app: &AppHandle, label: &'static str, has: bool) {
    let mut keyboard = held(&KEYBOARD);
    if has {
        let came = std::mem::replace(&mut *keyboard, Keyboard::In(label));
        drop(keyboard);
        // It came to the application while CYFR asks, by a press on that
        // window or as another program's went: it is CYFR's already, and
        // goes on to the window that asks.
        if label == MAIN
            && let Some(asking) = app.get_webview_window(SYSTEM)
        {
            let is_from_it = matches!(came, Keyboard::In(SYSTEM) | Keyboard::Left(SYSTEM));
            let is_given_back = is_from_it && WAS_HANDED_ON.load(Ordering::Acquire);
            if !is_given_back {
                WAS_HANDED_ON.store(true, Ordering::Release);
                let _ = asking.set_focus();
            }
        }
    } else if *keyboard == Keyboard::In(label) {
        *keyboard = Keyboard::Left(label);
        // Asked from another thread, it is looked at after whatever the
        // windows have to say now.
        let app = app.clone();
        tauri::async_runtime::spawn(async move {
            let _ = app.clone().run_on_main_thread(move || stays(&app, label));
        });
    }
}

/// The window of `label` lost the keyboard and is there still: its person is
/// at another program.
fn stays(app: &AppHandle, label: &'static str) {
    let mut keyboard = held(&KEYBOARD);
    if *keyboard == Keyboard::Left(label) && app.get_webview_window(label).is_some() {
        *keyboard = Keyboard::Elsewhere;
        WAS_HANDED_ON.store(false, Ordering::Release);
    }
}

/// The room that is left for the bar a desktop draws over a window, which
/// nobody tells before the window is there.
const FRAME: f64 = 48.0;

const TITLE: &str = "CYFR";
/// The title while something is there that the person has not seen. It stands
/// where others see it, and says no more.
const UNREAD: &str = "• CYFR";

/// Where each WebView is told that its data is, one folder for each
/// generation. On Windows that is its own store and browser process, which a
/// private WebView shares with any other of the same folder. On Linux it is
/// what the framework makes beside the private context, with salts and empty
/// stores in it and never a document.
#[cfg(any(target_os = "linux", windows))]
fn contexts(app: &AppHandle) -> tauri::Result<std::path::PathBuf> {
    Ok(app.path().app_cache_dir()?.join("contexts"))
}

/// Removes what a process before this one left, before there is a window.
pub(crate) fn clear(app: &AppHandle) {
    #[cfg(any(target_os = "linux", windows))]
    if let Ok(contexts) = contexts(app) {
        // Where there is none, nothing was left.
        let _ = std::fs::remove_dir_all(contexts);
    }
    #[cfg(not(any(target_os = "linux", windows)))]
    let _ = app;
}

/// Makes the window of `label`, and tells its WebView which it is: `made` is
/// kept in that instance alone.
pub(crate) fn make<R: Resource>(
    app: &AppHandle,
    label: &'static str,
    generation: u64,
    made: R,
) -> tauri::Result<()> {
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
        .on_download(|_, _| false);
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
    // A Mac has the program's menu whatever window there is. Elsewhere a
    // menu is a window's, and the application's has it.
    #[cfg(not(target_os = "macos"))]
    if label == MAIN {
        window = window.menu(crate::menu::bar(app)?);
    }
    // Where CYFR is not the program in front, a window of its own opens
    // without the focus, and the system is asked to call for its person's
    // attention. One that stands for a window that was put away is put away.
    let is_away = label == MAIN && WAS_PUT_AWAY.swap(false, Ordering::AcqRel);
    let calls = is_away || keyboard(app) == Keyboard::Elsewhere;
    window = window.focused(!calls);
    if label == SYSTEM {
        WAS_HANDED_ON.store(false, Ordering::Release);
        // No higher than its screen has room for, with the bar a desktop
        // draws over it: what it shows scrolls then, with its answers in
        // sight.
        window = window
            .inner_size(520.0, 640.0)
            .prevent_overflow_with_margin(tauri::LogicalSize::new(0.0, FRAME))
            .resizable(false)
            .center();
        if let Some(main) = app.get_webview_window(MAIN) {
            window = window.parent(&main)?;
        }
    }
    let window = window.build()?;
    window.resources_table().add(made);
    if is_away {
        let _ = window.minimize();
    } else if calls {
        let _ = window.request_user_attention(Some(UserAttentionType::Informational));
    }
    #[cfg(target_os = "linux")]
    {
        dying(&window)?;
        if label == SYSTEM {
            covering(app, &window)?;
        }
    }
    // Whose the keyboard is, each window says by itself, wherever it was made.
    let its = app.clone();
    window.on_window_event(move |event| {
        if let WindowEvent::Focused(has) = event {
            focused(&its, label, *has);
        }
    });
    let app = app.clone();
    window.on_window_event(move |event| {
        let shell = app.state::<Shell>();
        match event {
            // Closing the application's window quits. So does closing the
            // host's where there is no other; over the application it only
            // puts off what is asked.
            WindowEvent::CloseRequested { .. }
                if label == MAIN || app.get_webview_window(MAIN).is_none() =>
            {
                shell.quit(0);
            }
            WindowEvent::Focused(true) if label == MAIN => {
                shell.with(|homes, now| homes.wake(now));
            }
            WindowEvent::Focused(_)
            | WindowEvent::Moved(_)
            | WindowEvent::Resized(_)
            | WindowEvent::ScaleFactorChanged { .. }
                if label == SYSTEM =>
            {
                disturbed(&shell);
            }
            _ => {}
        }
    });
    Ok(())
}

/// The process of a page ended by itself, or never began. Its window goes: it
/// would stand there empty, and the host would not know.
#[cfg(any(target_os = "linux", target_os = "macos"))]
pub(crate) fn ended(window: &tauri::Window) {
    eprintln!("the page of the {} window ended by itself", window.label());
    if window.label() == MAIN {
        WAS_PUT_AWAY.store(window.is_minimized().unwrap_or(false), Ordering::Release);
    }
    let _ = window.destroy();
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

fn disturbed(shell: &Shell) {
    shell.with(|homes, now| {
        homes.system_disturbed(now);
        Vec::new()
    });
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
            disturbed(&app.state::<Shell>());
            // It is for whoever else hears it too.
            Some(false.to_value())
        });
    }
    Ok(())
}

/// Says in the title of the application's window whether something is
/// `unread`.
pub(crate) fn marks(app: &AppHandle, unread: bool) {
    if let Some(main) = app.get_webview_window(MAIN) {
        let _ = main.set_title(if unread { UNREAD } else { TITLE });
    }
}

/// Brings the app before its person, who pressed for it elsewhere: what the
/// host asks, where it asks, and the application otherwise. No system is made
/// to where nobody did.
pub(crate) fn front(app: &AppHandle, press: Option<String>) {
    let app = app.clone();
    let _ = app.clone().run_on_main_thread(move || {
        let mut windows = [SYSTEM, MAIN].into_iter();
        let Some(window) = windows.find_map(|label| app.get_webview_window(label)) else {
            return;
        };
        // On Linux a start may come with no press of anybody's: a window that
        // was put away stays so then, and the desktop is told.
        #[cfg(target_os = "linux")]
        {
            if press.is_some() {
                let _ = window.unminimize();
            }
            if let Ok(window) = window.gtk_window() {
                crate::press::front(&window, press.as_deref());
            }
        }
        #[cfg(not(target_os = "linux"))]
        let _ = window.unminimize();
        // The start that was pressed for handed on its right to the front.
        #[cfg(windows)]
        if let Ok(window) = window.hwnd() {
            prism_platform::front(window);
        }
        // A Mac brings a program to the front with the link it tells it of.
        #[cfg(not(target_os = "linux"))]
        drop(press);
    });
}

/// While the host asks, the application takes no pointer and no key: its
/// window is disabled for just as long as there is a system window, whichever
/// of the two was made first.
pub(crate) fn arrange(app: &AppHandle) {
    let Some(main) = app.get_webview_window(MAIN) else {
        return;
    };
    let system = app.get_webview_window(SYSTEM);
    let _ = main.set_enabled(system.is_none());
    // The keyboard goes from one of CYFR's windows to the other: what asks
    // has it where the application had it, and the application where what
    // asked had it as it went.
    let _ = match (system, keyboard(app)) {
        (Some(system), Keyboard::In(MAIN) | Keyboard::Left(MAIN)) => system.set_focus(),
        (None, Keyboard::Ours) => main.set_focus(),
        _ => Ok(()),
    };
}
