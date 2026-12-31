// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page could have WebView2 put on the screen beside it.

use std::io;
use std::sync::mpsc::channel;

use webview2_com::Microsoft::Web::WebView2::Win32::{ICoreWebView2_11, ICoreWebView2Controller};
use webview2_com::{
    CallDevToolsProtocolMethodCompletedHandler as Done, ContextMenuRequestedEventHandler,
    wait_with_pump,
};
use windows::Win32::Foundation::HWND;
use windows::Win32::UI::WindowsAndMessaging::{
    GA_ROOT, GWL_STYLE, GetAncestor, GetWindowLongW, WS_DISABLED,
};
use windows::core::{Interface as _, PCWSTR, w};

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
/// was pressed in its page, show none of a page's own dialogs, and open no menu
/// while its window is disabled. It answers once WebView2 has: DevTools' words
/// are WebView2's to change, which its system updates by itself. One that cannot
/// be told is `Unsupported`. It is called on the thread that made the WebView.
pub fn refuse(controller: &ICoreWebView2Controller) -> io::Result<()> {
    tell(controller).map_err(|why| {
        let said = format!("this WebView2 cannot be kept from opening windows of its own: {why}");
        io::Error::new(io::ErrorKind::Unsupported, said)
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
    // A page may have been pressed for a menu before its window was disabled,
    // and say so after. Its list and its day go by themselves then.
    let window = window_of(controller)?;
    let menus = ContextMenuRequestedEventHandler::create(Box::new(move |_, asked| {
        if let Some(asked) = asked.filter(|_| is_disabled(window)) {
            // SAFETY: WebView2 lends what it asks for the length of this call.
            // What was seen to opens nothing.
            unsafe { asked.SetHandled(true) }?;
        }
        Ok(())
    }));
    let mut token = 0;
    // SAFETY: WebView2 counts who holds the handler, and writes the token
    // before this returns.
    unsafe {
        view.cast::<ICoreWebView2_11>()?
            .add_ContextMenuRequested(&menus, &raw mut token)
    }?;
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

/// The program's window that the WebView of `controller` is in.
#[expect(unsafe_code, reason = "Win32 is C, and WebView2 is COM")]
fn window_of(controller: &ICoreWebView2Controller) -> windows::core::Result<HWND> {
    let mut within = HWND::default();
    // SAFETY: the controller is there for as long as it is borrowed, and has
    // written before it returns.
    unsafe { controller.ParentWindow(&raw mut within) }?;
    // SAFETY: it only looks.
    Ok(unsafe { GetAncestor(within, GA_ROOT) })
}

/// Whether `window` takes no press.
#[expect(unsafe_code, reason = "Win32 is C")]
fn is_disabled(window: HWND) -> bool {
    // SAFETY: it only looks, and says 0 of a window that is gone.
    let style = unsafe { GetWindowLongW(window, GWL_STYLE) };
    style.cast_unsigned() & WS_DISABLED.0 != 0
}
