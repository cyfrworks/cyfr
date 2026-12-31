// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page could have its engine put on the screen beside the page, or in
//! the place of its window: a window to pick files or a colour in or to print
//! from, and the page itself as the whole screen or as a picture over it. None
//! of it comes, whoever asks and whatever was pressed: it would lie over the
//! system window, and what a person picks is the host's to ask for
//! (`rest/pick.rs`). It is the engine that is told, each what it has a word for:
//! prism.md §5.3 lists them. What it has none for has no name in a page
//! (`DOCUMENT_START`), and what it asks a person's leave for is denied where the
//! window is made.

use tauri::WebviewWindow;

#[cfg(target_os = "linux")]
pub(crate) fn every_window(of: &WebviewWindow) -> tauri::Result<()> {
    use gtk::prelude::{ObjectExt as _, ToValue as _};
    of.with_webview(|webview| {
        // Each asks whether it was seen to. One that was, and was given
        // nothing, comes to nothing.
        let webview = webview.inner();
        for asks in [
            "enter-fullscreen",
            "print",
            "run-color-chooser",
            "run-file-chooser",
        ] {
            webview.connect_local(asks, false, |_| Some(true.to_value()));
        }
    })
}

#[cfg(target_os = "macos")]
pub(crate) fn every_window(of: &WebviewWindow) -> tauri::Result<()> {
    prism_platform::refuse(of.ns_window()?);
    Ok(())
}

/// A WebView that refuses to be told so is not left open.
#[cfg(windows)]
pub(crate) fn every_window(of: &WebviewWindow) -> tauri::Result<()> {
    crate::windows::tell(of, |webview| prism_platform::refuse(&webview.controller()))
}
