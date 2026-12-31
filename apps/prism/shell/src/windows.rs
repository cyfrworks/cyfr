// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The two windows. Each holds one WebView of its own label, made for one
//! embedded document that it never leaves, and keeps nothing: its store is
//! made with it and goes with it.

use prism_host::commands::{DOCUMENT_START, MAIN, SYSTEM, document_of, is_embedded};
use tauri::webview::{NewWindowResponse, PermissionResponse};
use tauri::{AppHandle, Manager as _, Resource, WebviewUrl, WebviewWindowBuilder, WindowEvent};

use crate::{Shell, refuse};

const TITLE: &str = "CYFR";
/// The title while something is there that the person has not seen. It stands
/// where others see it, and says no more.
const UNREAD: &str = "• CYFR";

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
    refuse::every_window(&window)?;
    #[cfg(target_os = "linux")]
    if label == SYSTEM {
        covering(app, &window)?;
    }
    Ok(())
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

/// While the host asks, the application takes no pointer and no key: its
/// window is disabled for just as long as there is a system window, whichever
/// of the two was made first.
///
/// On macOS the framework disables a window by a sheet over it. That lies over
/// the system window too, and takes its presses.
pub(crate) fn arrange(app: &AppHandle) {
    let Some(main) = app.get_webview_window(MAIN) else {
        return;
    };
    let system = app.get_webview_window(SYSTEM);
    #[cfg(target_os = "macos")]
    if let Ok(main) = main.ns_window() {
        prism_platform::hold(main, system.is_some());
    }
    #[cfg(not(target_os = "macos"))]
    let _ = main.set_enabled(system.is_none());
    let _ = match system {
        Some(system) => system.set_focus(),
        None => main.set_focus(),
    };
}
