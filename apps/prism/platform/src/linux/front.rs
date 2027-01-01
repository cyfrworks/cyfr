// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whose window is in front, by an X server's own word.

use std::ffi::{c_int, c_void};

/// `GDK_WINDOW_FOREIGN` (`gdkwindow.h`).
const FOREIGN: c_int = 4;

// The library is the shell's to link, which has the windows of it.
#[expect(unsafe_code, reason = "GDK is C")]
unsafe extern "C" {
    fn gdk_screen_get_default() -> *mut c_void;
    fn gdk_screen_get_active_window(screen: *mut c_void) -> *mut c_void;
    fn gdk_window_get_window_type(window: *mut c_void) -> c_int;
    fn g_object_unref(object: *mut c_void);
}

/// Whether the window in front is another program's. The server is asked, which knows
/// it before this program has heard of it. None is known where a desktop does not say,
/// as on Wayland. It is called on the main thread, once there is a window.
#[expect(unsafe_code, reason = "GDK is C")]
pub fn is_another_in_front() -> bool {
    // SAFETY: there is a display once there is a window.
    let screen = unsafe { gdk_screen_get_default() };
    if screen.is_null() {
        return false;
    }
    // SAFETY: it is the screen that GDK has just handed out.
    let front = unsafe { gdk_screen_get_active_window(screen) };
    if front.is_null() {
        return false;
    }
    // SAFETY: GDK handed it out just now, and it is this function's until it is let go.
    let kind = unsafe { gdk_window_get_window_type(front) };
    // SAFETY: as above, and nothing has it after this.
    unsafe { g_object_unref(front) };
    kind == FOREIGN
}
