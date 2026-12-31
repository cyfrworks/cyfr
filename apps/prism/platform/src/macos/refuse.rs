// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page could have WebKit put on the screen beside it, or tell to a
//! network (`swift/Refuse.swift`).

use std::ffi::c_void;

#[expect(unsafe_code, reason = "WebKit is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_window_refuse(window: usize);
}

/// Has the WebView in the program's own `window` open nothing beside its page,
/// and reach no network. It is called on the main thread.
pub fn refuse(window: *const c_void) {
    prism_window_refuse(window.addr());
}
