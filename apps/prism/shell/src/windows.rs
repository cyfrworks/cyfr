// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The two windows. Each holds one WebView of its own label, made for one
//! embedded document that it never leaves, and keeps nothing: its store is
//! made with it and goes with it.

use prism_host::commands::{DOCUMENT_START, MAIN, SYSTEM, document_of, is_embedded};
<<<<<<< HEAD
use tauri::webview::NewWindowResponse;
use tauri::{
    AppHandle, Manager as _, Resource, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent,
};
=======
#[cfg(windows)]
use tauri::webview::PlatformWebview;
use tauri::webview::{NewWindowResponse, PermissionResponse};
use tauri::{AppHandle, Manager as _, Resource, WebviewUrl, WebviewWindowBuilder, WindowEvent};
>>>>>>> origin/na/wall-refuse

use crate::{Shell, refuse};

const TITLE: &str = "CYFR";
/// The title while something is there that the person has not seen. It stands
/// where others see it, and says no more.
const UNREAD: &str = "• CYFR";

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
pub fn make<R: Resource>(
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
<<<<<<< HEAD
    // A Mac has the program's menu whatever window there is. Elsewhere a
    // menu is a window's, and the application's has it.
    #[cfg(not(target_os = "macos"))]
    if label == MAIN {
        window = window.menu(crate::menu::bar(app)?);
=======
    #[cfg(windows)]
    {
        window = window.additional_browser_args(ENGINE).visible(false);
    }
    #[cfg(target_os = "linux")]
    {
        window = window.proxy_url(NOWHERE.parse().expect("it is an address"));
>>>>>>> origin/na/wall-refuse
    }
    if label == SYSTEM {
        window = window.inner_size(520.0, 640.0).resizable(false);
        if let Some(main) = app.get_webview_window(MAIN) {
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
    window.resources_table().add(made);
    let is_told = refuse::every_window(&window);
    #[cfg(target_os = "linux")]
<<<<<<< HEAD
    {
        dying(&window)?;
        if label == SYSTEM {
            covering(app, &window)?;
        }
    }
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
=======
    let is_told = is_told.and_then(|()| match label {
        SYSTEM => covering(app, &window),
        _ => Ok(()),
>>>>>>> origin/na/wall-refuse
    });
    // WebView2 alone can refuse, and is seen once it has not.
    #[cfg(windows)]
    let is_told = is_told
        .and_then(|()| dying(&window))
        .and_then(|()| window.show());
    if is_told.is_err() {
        // None stays open whose engine does as a page says.
        let _ = window.destroy();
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
        // Closing the application's window quits. So does closing the host's
        // where there is no other; over the application it only puts off what
        // is asked.
        WindowEvent::CloseRequested { .. }
            if label == MAIN || app.get_webview_window(MAIN).is_none() =>
        {
            shell.quit(0);
        }
        WindowEvent::Focused(true) if label == MAIN && shell.has(MAIN) => {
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
}

/// The process of a page ended by itself, or never began. Its window goes: it
/// would stand there empty, and the host would not know.
#[cfg(windows)]
fn ended(window: &tauri::Window) {
    eprintln!("the page of the {} window ended by itself", window.label());
    let _ = window.destroy();
}

/// Hears of that where the framework does not tell it.
#[cfg(windows)]
fn dying(window: &tauri::WebviewWindow) -> tauri::Result<()> {
    let its = window.as_ref().window();
    tell(window, move |webview| {
        prism_platform::page_ends(&webview.controller(), move || ended(&its))
    })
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

/// The process of a page ended by itself, or never began. Its window goes: it
/// would stand there empty, and the host would not know.
#[cfg(any(target_os = "linux", target_os = "macos"))]
pub(crate) fn ended(window: &tauri::Window) {
    eprintln!("the page of the {} window ended by itself", window.label());
    let _ = window.destroy();
}

/// Hears of that where the framework does not tell it.
#[cfg(target_os = "linux")]
fn dying(window: &WebviewWindow) -> tauri::Result<()> {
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
fn covering(app: &AppHandle, window: &WebviewWindow) -> tauri::Result<()> {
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

<<<<<<< HEAD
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
        let _ = window.unminimize();
        #[cfg(target_os = "linux")]
        if let Ok(window) = window.gtk_window() {
            crate::press::front(&window, press.as_deref());
        }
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
=======
/// While the host asks, the application takes no pointer and no key, for just as
/// long as there is a system window, whichever of the two was made first.
///
/// Each system has its own way. Windows disables a window. On Linux the system
/// window is modal to the program: GTK ends the program where a window is
/// disabled while its page has one open to choose a day in. On macOS the
/// framework disables a window by a sheet, which lies over the system window
/// too and takes its presses, so every window but the system's is held.
pub fn arrange(app: &AppHandle) {
    let system = app.get_webview_window(SYSTEM);
    #[cfg(target_os = "macos")]
    prism_platform::hold(system.as_ref().and_then(|it| it.ns_window().ok()));
    #[cfg(target_os = "linux")]
    if let Some(asking) = system.as_ref().and_then(|it| it.gtk_window().ok()) {
        use gtk::prelude::GtkWindowExt as _;
        asking.set_modal(true);
    }
>>>>>>> origin/na/wall-refuse
    let Some(main) = app.get_webview_window(MAIN) else {
        return;
    };
    #[cfg(windows)]
    let _ = main.set_enabled(system.is_none());
    let _ = match system {
        Some(system) => system.set_focus(),
        None => main.set_focus(),
    };
}
