// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use windows::Win32::Foundation::HWND;
use windows::Win32::UI::WindowsAndMessaging::{
    GWLP_HWNDPARENT, SW_SHOWMINNOACTIVE, SetForegroundWindow, SetWindowLongPtrW, ShowWindow,
};

/// Brings `window` to the front where the system lets this program: it is in
/// front already, or one that is handed the right on. Elsewhere the system
/// marks it in the taskbar, and leaves the person where they are.
#[expect(
    unsafe_code,
    reason = "which window is in front is the system's to say"
)]
pub fn front(window: HWND) {
    // SAFETY: it is told of a window by its handle, and answers one that is
    // gone by an error.
    let _ = unsafe { SetForegroundWindow(window) };
}

/// Shows `window` put away, and leaves the keyboard where it is.
#[expect(
    unsafe_code,
    reason = "a window without the keyboard is the system's to show"
)]
pub fn shows_put_away(window: HWND) {
    // SAFETY: as above.
    let _ = unsafe { ShowWindow(window, SW_SHOWMINNOACTIVE) };
}

/// Has `window` stay as the one goes that owns it: the system ends both at once.
/// It is called on the thread that made them.
#[expect(
    unsafe_code,
    reason = "which window owns another is the system's to say"
)]
pub fn stands_alone(window: HWND) {
    // SAFETY: as above, and none is an owner too.
    let _ = unsafe { SetWindowLongPtrW(window, GWLP_HWNDPARENT, 0) };
}
