// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who has the keyboard, by an X server's own word.

use std::ffi::{c_char, c_int, c_ulong, c_void};

// The libraries are the shell's to link, which has windows of them.
#[expect(unsafe_code, reason = "GDK and Xlib are C")]
unsafe extern "C" {
    fn gdk_display_get_default() -> *mut c_void;
    fn gdk_x11_display_get_xdisplay(display: *mut c_void) -> *mut c_void;
    fn gdk_x11_window_lookup_for_display(display: *mut c_void, window: c_ulong) -> *mut c_void;
    fn g_type_from_name(name: *const c_char) -> usize;
    fn g_type_check_instance_is_a(instance: *mut c_void, of: usize) -> c_int;
    fn XGetInputFocus(display: *mut c_void, window: *mut c_ulong, reverts: *mut c_int) -> c_int;
}

/// Whether another program's window has the keyboard, or none. The server is asked,
/// which knows it before this program has heard of it. On Wayland nobody says so, and
/// none is known to. It is called on the main thread, once there is a window.
#[expect(unsafe_code, reason = "GDK and Xlib are C")]
pub fn is_another_in_front() -> bool {
    // SAFETY: it takes nothing.
    let display = unsafe { gdk_display_get_default() };
    // SAFETY: the name is the program's own and ends in a zero.
    let x11 = unsafe { g_type_from_name(c"GdkX11Display".as_ptr()) };
    // SAFETY: a display is an object, and of none it says that it is not one.
    let is_x11 = x11 != 0 && unsafe { g_type_check_instance_is_a(display, x11) } != 0;
    if !is_x11 {
        return false;
    }
    let (mut window, mut reverts) = (0, 0);
    // SAFETY: it is such a display.
    let server = unsafe { gdk_x11_display_get_xdisplay(display) };
    // SAFETY: the connection is GDK's for as long as the program is, and both are
    // written to.
    unsafe { XGetInputFocus(server, &raw mut window, &raw mut reverts) };
    // SAFETY: it looks among this program's own, by a number.
    unsafe { gdk_x11_window_lookup_for_display(display, window) }.is_null()
}
