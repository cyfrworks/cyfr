// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page could have its engine put on the screen beside the page: a
//! window to pick files or a colour in, or to print from, and itself over all
//! of the screen. None is given to a WebView, whoever asks and whatever its
//! person pressed: it would lie over the system window or all around it, and what a person picks is the host's to ask for
//! (`rest/pick.rs`). It is the engine that is told. What an engine has no such
//! word for has no name in a page (`DOCUMENT_START`), and what it asks a
//! person's leave for is denied where the window is made.

use tauri::WebviewWindow;

#[cfg(target_os = "linux")]
pub(crate) fn every_window(of: &WebviewWindow) -> tauri::Result<()> {
    use gtk::prelude::{ObjectExt as _, ToValue as _};
    of.with_webview(|webview| {
        // Each asks whether it was seen to. One that was, and was given
        // nothing, comes to nothing.
        for asks in [
            "enter-fullscreen",
            "print",
            "run-color-chooser",
            "run-file-chooser",
        ] {
            let webview = webview.inner();
            webview.connect_local(asks, false, |_| Some(true.to_value()));
        }
    })
}

#[cfg(target_os = "macos")]
pub(crate) fn every_window(of: &WebviewWindow) -> tauri::Result<()> {
    prism_platform::refuse(of.ns_window()?);
    Ok(())
}

/// A WebView that cannot be told so is not shown.
#[cfg(windows)]
pub(crate) fn every_window(of: &WebviewWindow) -> tauri::Result<()> {
    let (tells, told) = std::sync::mpsc::channel();
    // Here, on the thread that made it, it is told before this returns.
    of.with_webview(move |webview| {
        let _ = tells.send(prism_platform::refuse(&webview.controller()));
    })?;
    let told = told.try_recv().map_err(std::io::Error::other)?;
    Ok(told.map_err(std::io::Error::other)?)
}
