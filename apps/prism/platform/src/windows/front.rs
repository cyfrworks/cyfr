// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use windows::Win32::Foundation::HWND;
use windows::Win32::UI::WindowsAndMessaging::SetForegroundWindow;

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
