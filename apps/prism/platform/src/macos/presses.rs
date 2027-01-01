// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is pressed in a window of the program's (`swift/Presses.swift`).

use std::ffi::c_void;
use std::io;

#[expect(unsafe_code, reason = "AppKit is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_window_presses(window: usize, tells: extern "C" fn());
}

/// Has `tells` called each time that a person presses in the program's own
/// `window`, from now and until another is asked about: with the first button,
/// or a key that presses what has the keyboard. It is called on the main
/// thread, and so is `tells`.
pub fn presses(window: *const c_void, tells: extern "C" fn()) -> io::Result<()> {
    prism_window_presses(window.addr(), tells);
    Ok(())
}
