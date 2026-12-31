// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A page whose process ends by itself.

use std::io;

use webview2_com::Microsoft::Web::WebView2::Win32::{
    COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED as BROWSER,
    COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED as RENDERER, ICoreWebView2Controller,
};
use webview2_com::ProcessFailedEventHandler;

/// Has `then` called when the page of `controller` is gone, by the end of its
/// own process or of the engine's whole one, which leaves the window empty.
/// What else of the engine's ends, it starts again by itself. It is called on
/// the thread that made the WebView, and so is `then`.
#[expect(unsafe_code, reason = "WebView2 is COM")]
pub fn page_ends(
    controller: &ICoreWebView2Controller,
    then: impl Fn() + 'static,
) -> io::Result<()> {
    let hears = ProcessFailedEventHandler::create(Box::new(move |_, failed| {
        let mut kind = Default::default();
        if let Some(failed) = failed {
            // SAFETY: WebView2 lends what it tells for the length of this call.
            unsafe { failed.ProcessFailedKind(&raw mut kind) }?;
        }
        if [BROWSER, RENDERER].contains(&kind) {
            then();
        }
        Ok(())
    }));
    let mut token = 0;
    // SAFETY: the controller is there for as long as it is borrowed.
    let view = unsafe { controller.CoreWebView2() }?;
    // SAFETY: WebView2 counts who holds the handler, and writes the token
    // before this returns.
    Ok(unsafe { view.add_ProcessFailed(&hears, &raw mut token) }?)
}
