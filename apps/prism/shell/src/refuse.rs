// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page could have its engine put on the screen beside the page, or in
//! the place of its window: a window to pick files or a colour in or to print
//! from, and the page itself as the whole screen or as a picture over it. None
//! of it comes, whoever asks and whatever was pressed: it would lie over the
//! system window, and what a person picks is the host's to ask for
//! (`rest/pick.rs`). It is the engine that is told, each what it has a word for:
//! prism.md §5.3 lists them. What WebView2 has none for has no name in a page
//! (`DOCUMENT_START`), and what an engine asks a person's leave for is denied
//! where the window is made.

use tauri::WebviewWindow;

#[cfg(target_os = "linux")]
pub(crate) fn every_window(of: &WebviewWindow) -> tauri::Result<()> {
    use gtk::prelude::{ObjectExt as _, ObjectType as _, ToValue as _};
    of.with_webview(|webview| {
        // Each asks whether it was seen to. One that was, and was given
        // nothing, comes to nothing.
        let webview = webview.inner();
        if let Some(view) = std::ptr::NonNull::new(webview.as_ptr().cast()) {
            prism_platform::refuse(view);
        }
        for asks in [
            "enter-fullscreen",
            "print",
            "run-color-chooser",
            "run-file-chooser",
            "script-dialog",
        ] {
            webview.connect_local(asks, false, |_| Some(true.to_value()));
        }
    })
}

#[cfg(target_os = "macos")]
pub(crate) fn every_window(of: &WebviewWindow) -> tauri::Result<()> {
    Ok(prism_platform::refuse(of.ns_window()?)?)
}

#[cfg(windows)]
pub(crate) fn every_window(of: &WebviewWindow) -> tauri::Result<()> {
    crate::windows::tell(of, |webview| prism_platform::refuse(&webview.controller()))
}
