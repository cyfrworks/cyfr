// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A window of the program's that takes nothing, and is made the active one.

use std::cell::RefCell;
use std::io;
use std::rc::Rc;

use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::UI::Input::KeyboardAndMouse::IsWindowEnabled;
use windows::Win32::UI::Shell::{DefSubclassProc, RemoveWindowSubclass, SetWindowSubclass};
use windows::Win32::UI::WindowsAndMessaging::{WA_INACTIVE, WM_ACTIVATE, WM_NCDESTROY};

/// What tells this from whatever else hears the window's messages.
const THIS: usize = 0x6163_7476;

thread_local! {
    static TELLS: RefCell<Option<Rc<dyn Fn()>>> = const { RefCell::new(None) };
}

/// Has `tells` called each time that the program's own `window` is made the active
/// one while it takes nothing, as by a press in the taskbar: Windows gives the
/// keyboard to no window then. It is called on the thread that has the window, and
/// so is `tells`, while the system is at it yet.
#[expect(unsafe_code, reason = "Win32 is C")]
pub fn active_in_vain(window: HWND, tells: impl Fn() + 'static) -> io::Result<()> {
    TELLS.set(Some(Rc::new(tells)));
    // SAFETY: the window is this thread's, and `hears` is there for as long as
    // the program is.
    match unsafe { SetWindowSubclass(window, Some(hears), THIS, 0) }.as_bool() {
        true => Ok(()),
        false => Err(io::Error::last_os_error()),
    }
}

#[expect(unsafe_code, reason = "Win32 is C, and calls it by its own rules")]
unsafe extern "system" fn hears(
    window: HWND,
    message: u32,
    with: WPARAM,
    of: LPARAM,
    this: usize,
    _: usize,
) -> LRESULT {
    // What it says first is in the lower half of its word.
    let is_active = message == WM_ACTIVATE && u32::from(with.0 as u16) != WA_INACTIVE;
    // SAFETY: it only looks.
    let takes_any = || unsafe { IsWindowEnabled(window) }.as_bool();
    if is_active
        && !takes_any()
        && let Some(tells) = TELLS.with_borrow(Clone::clone)
    {
        tells();
    }
    if message == WM_NCDESTROY {
        // SAFETY: it is this thread's window, and is there until it returns.
        let _ = unsafe { RemoveWindowSubclass(window, Some(hears), this) };
    }
    // SAFETY: it is what Windows called this with.
    unsafe { DefSubclassProc(window, message, with, of) }
}
