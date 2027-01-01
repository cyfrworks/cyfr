// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::io;

use webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2Controller;
use windows::Win32::Foundation::HWND;
use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;

/// For as long as it is held, a page takes no press.
pub struct Still(isize);

/// Has the page in the WebView of `controller` take no press until what this
/// hands back is dropped. It is called on the thread that made the WebView.
#[expect(unsafe_code, reason = "Win32 is C, and WebView2 is COM")]
pub fn still(controller: &ICoreWebView2Controller) -> io::Result<Still> {
    let mut within = HWND::default();
    // SAFETY: the controller is there for as long as it is borrowed, and has
    // written before it returns.
    unsafe { controller.ParentWindow(&raw mut within) }?;
    takes_presses(within, false);
    Ok(Still(within.0 as isize))
}

impl Drop for Still {
    fn drop(&mut self) {
        takes_presses(HWND(self.0 as *mut _), true);
    }
}

#[expect(unsafe_code, reason = "Win32 is C")]
fn takes_presses(window: HWND, does: bool) {
    // SAFETY: a window that is gone by then is refused.
    let _ = unsafe { EnableWindow(window, does) };
}
