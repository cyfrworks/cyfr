// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use windows::Win32::Foundation::HWND;
use windows::Win32::UI::WindowsAndMessaging::{
    ASFW_ANY, AllowSetForegroundWindow, GWLP_HWNDPARENT, SW_SHOWMINNOACTIVE, SetForegroundWindow,
    SetWindowLongPtrW, ShowWindow,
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

/// Hands on the right to the front, which this program has as its person presses in
/// it, to whichever asks for it next, until they press elsewhere. It is for what they
/// pressed for that comes by another program once this one is gone.
///
/// Any other program has the right too until then. Windows gives it to one alone by
/// the number of its process, and nobody here has that: the framework starts the
/// installer and says none, and Windows' own shell starts the newer app. Handed on by
/// the installer as it opens the app, it does not reach it: the app stays behind.
#[expect(
    unsafe_code,
    reason = "who may come to the front is the system's to say"
)]
pub fn hands_on_front() {
    // SAFETY: it is told of no memory. Where this program has no such right nothing
    // comes of it.
    let _ = unsafe { AllowSetForegroundWindow(ASFW_ANY) };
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
