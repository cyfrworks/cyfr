// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A window that takes nothing while another one asks (`swift/Hold.swift`).

use std::ffi::c_void;

#[expect(unsafe_code, reason = "AppKit is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_window_hold(window: usize, is_held: bool);
}

/// Has the program's own `window` take no pointer and no key, or take them
/// again. It is called on the main thread.
pub fn hold(window: *const c_void, is_held: bool) {
    prism_window_hold(window.addr(), is_held);
}
