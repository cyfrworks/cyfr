// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page could have WebView2 put on the screen beside it.

use webview2_com::CallDevToolsProtocolMethodCompletedHandler;
use webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2Controller;
use windows::core::{Result, w};

/// Has the WebView of `controller` open no window to pick files in, whatever
/// was pressed in its page. WebView2 has no word for that but DevTools': who
/// asks for files is then told to whoever listens there, and nobody does. It is
/// called on the thread that made the WebView.
#[expect(unsafe_code, reason = "WebView2 is COM")]
pub fn refuse(controller: &ICoreWebView2Controller) -> Result<()> {
    // SAFETY: the controller is there for as long as it is borrowed.
    let view = unsafe { controller.CoreWebView2() }?;
    for (method, with) in [
        (w!("Page.enable"), w!("{}")),
        (
            w!("Page.setInterceptFileChooserDialog"),
            w!(r#"{"enabled":true}"#),
        ),
    ] {
        let done = CallDevToolsProtocolMethodCompletedHandler::create(Box::new(|came, _| came));
        // SAFETY: both texts are the program's own, and WebView2 counts who
        // holds the handler.
        unsafe { view.CallDevToolsProtocolMethod(method, with, &done) }?;
    }
    Ok(())
}
