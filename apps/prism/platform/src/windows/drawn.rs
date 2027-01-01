// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How large a page is drawn.

use std::io;

use webview2_com::Microsoft::Web::WebView2::Win32::{
    ICoreWebView2Controller, ICoreWebView2Controller3,
};
use windows::core::Interface as _;

/// How many of the screen's pixels stand for one of the page's in the WebView of
/// `controller`: what its screen asks for, and more where its person has Windows
/// make text larger, which makes the whole page larger and no window's own
/// measure. It is called on the thread that made the WebView.
#[expect(unsafe_code, reason = "WebView2 is COM")]
pub fn drawn(controller: &ICoreWebView2Controller) -> io::Result<f64> {
    let controller = controller.cast::<ICoreWebView2Controller3>()?;
    let mut scale = 1.0;
    // SAFETY: the controller is held, and has written before this returns.
    unsafe { controller.RasterizationScale(&raw mut scale) }?;
    Ok(scale)
}
