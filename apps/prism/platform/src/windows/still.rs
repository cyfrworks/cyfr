// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::io;

use webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2Controller;
use windows::Win32::Foundation::HWND;
use windows::Win32::UI::Input::KeyboardAndMouse::EnableWindow;

/// For as long as it is held, a page takes no press. One that took none already
/// is another's to give back. It is for a menu over the page, which Windows may
/// have hear nothing of the pointer, however it was opened: from the loop
/// ([`crate::later`]), as CYFR's is, or from a call of the framework's, which
/// would hold a card up besides.
pub struct Still(Option<isize>);

/// Has the page in the WebView of `controller` take no press until what this
/// hands back is dropped. It is called on the thread that made the WebView.
#[expect(unsafe_code, reason = "Win32 is C, and WebView2 is COM")]
pub fn still(controller: &ICoreWebView2Controller) -> io::Result<Still> {
    let mut within = HWND::default();
    // SAFETY: the controller is there for as long as it is borrowed, and has
    // written before it returns.
    unsafe { controller.ParentWindow(&raw mut within) }?;
    let did = takes_presses(within, false);
    Ok(Still(did.then_some(within.0 as isize)))
}

impl Drop for Still {
    fn drop(&mut self) {
        if let Some(window) = self.0 {
            takes_presses(HWND(window as *mut _), true);
        }
    }
}

/// Has `window` take presses or none, and says whether it did until now.
#[expect(unsafe_code, reason = "Win32 is C")]
fn takes_presses(window: HWND, does: bool) -> bool {
    // SAFETY: a window that is gone by then is refused.
    let did_not = unsafe { EnableWindow(window, does) };
    !did_not.as_bool()
}
