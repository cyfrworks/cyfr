// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the thread's own message loop does by itself.

use windows::Win32::Foundation::HWND;
use windows::Win32::UI::WindowsAndMessaging::{KillTimer, SetTimer};

use crate::later::goes_on;

#[expect(unsafe_code, reason = "Win32 is C, and calls it by its own rules")]
unsafe extern "system" fn goes(_: HWND, _: u32, timer: usize, _: u32) {
    // SAFETY: the timer is this thread's, and is the one that says so now.
    let _ = unsafe { KillTimer(None, timer) };
    goes_on();
}

/// Has the message loop call `goes_on` once, in a turn after this one.
#[expect(unsafe_code, reason = "Win32 is C")]
pub fn calls_back() {
    // SAFETY: the timer is of no window, and what it calls is there for as long
    // as the program is.
    let timer = unsafe { SetTimer(None, 0, 0, Some(goes)) };
    // A system that has no timer left has it done at once.
    if timer == 0 {
        goes_on();
    }
}
