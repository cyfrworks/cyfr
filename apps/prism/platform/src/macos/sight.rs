// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The application's window out of its person's sight, while the program goes
//! on (`swift/Sight.swift`).

use std::ffi::c_void;

#[expect(unsafe_code, reason = "AppKit is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_window_hide(window: usize);
    safe fn prism_window_hide_no_more();
    safe fn prism_program_hears_of_the_dock();
    safe fn prism_window_in_dock(window: usize) -> u8;
    safe fn prism_program_comes_forward();
}

/// Puts the program's own `window` out of sight, once it has left the whole
/// screen where it has that. It is called on the main thread.
pub fn hides(window: *const c_void) {
    prism_window_hide(window.addr());
}

/// It is to be seen again, whether it is out of sight by now or on its way.
pub fn hides_no_more() {
    prism_window_hide_no_more();
}

/// How a window stands with the Dock.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InDock {
    No,
    /// It is there, or on its way there.
    Yes,
    /// It is on its way back.
    Leaves,
}

/// Has `in_dock` know of each window from now. It is called on the main thread, before
/// there is one.
pub fn hears_of_the_dock() {
    prism_program_hears_of_the_dock();
}

/// How the program's own `window` stands with the Dock. It is called on the main
/// thread.
pub fn in_dock(window: *const c_void) -> InDock {
    match prism_window_in_dock(window.addr()) {
        0 => InDock::No,
        1 => InDock::Yes,
        _ => InDock::Leaves,
    }
}

/// Has the program be the one in front, as its person presses for it. It is called
/// on the main thread.
pub fn comes_forward() {
    prism_program_comes_forward();
}

/// Whether another program is in front, which nobody is known to be: as a click brings
/// this one back, a Mac names the one before it for a moment longer.
pub fn is_another_in_front() -> bool {
    false
}
