// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The two windows. Each holds one WebView of its own label, made for one
//! embedded document that it never leaves, and keeps nothing: its store is
//! made with it and goes with it.

use prism_host::commands::{MAIN, SYSTEM, document_of, is_embedded};
use tauri::webview::NewWindowResponse;
use tauri::{AppHandle, Manager as _, WebviewUrl, WebviewWindowBuilder, WindowEvent};

use crate::Shell;

const TITLE: &str = "CYFR";

/// Where the framework keeps the contexts it makes beside the private ones,
/// which no document is ever in: their own salts and empty stores.
#[cfg(target_os = "linux")]
fn contexts(app: &AppHandle) -> tauri::Result<std::path::PathBuf> {
    Ok(app.path().app_cache_dir()?.join("contexts"))
}

/// Removes what a process before this one left, before there is a window.
pub(crate) fn clear(app: &AppHandle) {
    #[cfg(target_os = "linux")]
    if let Ok(contexts) = contexts(app) {
        // Where there is none, nothing was left.
        let _ = std::fs::remove_dir_all(contexts);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = app;
}

pub(crate) fn make(app: &AppHandle, label: &'static str, generation: u64) -> tauri::Result<()> {
    let document = document_of(label).unwrap_or_default();
    let mut window = WebviewWindowBuilder::new(app, label, WebviewUrl::App(document.into()))
        .title(TITLE)
        .incognito(true)
        .devtools(false)
        .general_autofill_enabled(false)
        .disable_drag_drop_handler()
        .on_navigation(move |url| is_embedded(label, url.as_str()))
        .on_new_window(|_, _| NewWindowResponse::Deny)
        .on_download(|_, _| false);
    // The framework gives the program's scheme to one context for each
    // directory it is told, and on Linux a private WebView has a context of
    // its own. So each is told another, or only the first would load.
    #[cfg(target_os = "linux")]
    {
        let name = format!("{label}-{generation}");
        window = window.data_directory(contexts(app)?.join(name));
    }
    let main = app.get_webview_window(MAIN).filter(|_| label == SYSTEM);
    if let Some(main) = &main {
        window = window.parent(main)?;
    }
    if label == SYSTEM {
        window = window.inner_size(520.0, 640.0).resizable(false).center();
    }
    let window = window.build()?;
    // While the host asks, the application takes no pointer and no key.
    if let Some(main) = &main {
        main.set_enabled(false)?;
    }
    let app = app.clone();
    window.on_window_event(move |event| match event {
        WindowEvent::Destroyed => {
            if label == SYSTEM
                && let Some(main) = app.get_webview_window(MAIN)
            {
                let _ = main.set_enabled(true);
                let _ = main.set_focus();
            }
            app.state::<Shell>().gone(label, generation);
        }
        WindowEvent::Focused(_)
        | WindowEvent::Moved(_)
        | WindowEvent::Resized(_)
        | WindowEvent::ScaleFactorChanged { .. }
            if label == SYSTEM =>
        {
            app.state::<Shell>().with(|homes, now| {
                homes.system_disturbed(now);
                Vec::new()
            });
        }
        _ => {}
    });
    Ok(())
}
