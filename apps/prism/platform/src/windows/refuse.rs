// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page could have WebView2 put on the screen beside it.

use std::io;
use std::sync::mpsc::channel;

use webview2_com::CallDevToolsProtocolMethodCompletedHandler as Done;
use webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2Controller;
use webview2_com::wait_with_pump;
use windows::core::{PCWSTR, w};

/// DevTools' word for no window to pick files in: who asks for files is then
/// told to whoever listens there, and nobody does.
const FILES: [(PCWSTR, PCWSTR); 2] = [
    (w!("Page.enable"), w!("{}")),
    (
        w!("Page.setInterceptFileChooserDialog"),
        w!(r#"{"enabled":true}"#),
    ),
];

/// Has the WebView of `controller` open no window to pick files in, whatever
/// was pressed in its page, and show none of a page's own dialogs. It answers
/// once WebView2 has: DevTools' words are WebView2's to change, which its
/// system updates by itself. It is called on the thread that made the WebView.
pub fn refuse(controller: &ICoreWebView2Controller) -> io::Result<()> {
    tell(controller).map_err(|why| {
        let said = format!("this WebView2 cannot be kept from opening windows of its own: {why}");
        io::Error::other(said)
    })
}

#[expect(unsafe_code, reason = "WebView2 is COM")]
fn tell(controller: &ICoreWebView2Controller) -> webview2_com::Result<()> {
    // SAFETY: the controller is there for as long as it is borrowed.
    let view = unsafe { controller.CoreWebView2() }?;
    // SAFETY: the WebView is held by `view`.
    let settings = unsafe { view.Settings() }?;
    // SAFETY: the settings are held by `settings`.
    unsafe { settings.SetAreDefaultScriptDialogsEnabled(false) }?;
    // Both are asked before either is waited for: a page has its document from
    // this very thread, which hands it on as it waits. So none runs untold.
    let asked = FILES.map(|(method, with)| {
        let (tells, told) = channel();
        let done = Done::create(Box::new(move |came, _| {
            let _ = tells.send(came);
            Ok(())
        }));
        // SAFETY: both texts are the program's own and end in a zero, and
        // WebView2 counts who holds the handler.
        unsafe { view.CallDevToolsProtocolMethod(method, with, &done) }.map(|()| told)
    });
    for told in asked {
        wait_with_pump(told?)??;
    }
    Ok(())
}
