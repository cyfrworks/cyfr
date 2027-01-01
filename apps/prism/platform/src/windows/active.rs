// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which of the program's windows its person is at, by Windows' own word, and
//! that the page in it hears them.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::io;
use std::rc::Rc;

use webview2_com::Microsoft::Web::WebView2::Win32::{
    COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC, ICoreWebView2Controller,
};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::UI::Shell::{DefSubclassProc, RemoveWindowSubclass, SetWindowSubclass};
use windows::Win32::UI::WindowsAndMessaging::{
    GA_ROOT, GetAncestor, GetForegroundWindow, GetWindowThreadProcessId, IsIconic, WM_ACTIVATE,
    WM_NCACTIVATE, WM_NCDESTROY,
};

/// What tells this from whatever else hears the window's messages.
const THIS: usize = 0x6163_7476;

thread_local! {
    /// By the window that each is for.
    static TELLS: RefCell<BTreeMap<isize, Rc<dyn Fn()>>> = const { RefCell::new(BTreeMap::new()) };
}

/// The window in front, where it is this program's own. As Narrator presses, Windows
/// names for a moment the engine's window within it, which is of another process.
#[expect(unsafe_code, reason = "the window in front has no safe way in")]
pub(super) fn in_front() -> Option<HWND> {
    // SAFETY: it takes nothing.
    let named = unsafe { GetForegroundWindow() };
    {
        let mut p = 0;
        let t = unsafe { GetWindowThreadProcessId(named, Some(&mut p)) };
        let mut c = [0u16; 64];
        let n = unsafe { windows::Win32::UI::WindowsAndMessaging::GetClassNameW(named, &mut c) };
        eprintln!(
            "TRACE   front {:?} process {p} thread {t} {} me {}",
            named.0,
            String::from_utf16_lossy(&c[..n.max(0) as usize]),
            std::process::id()
        );
    }
    // SAFETY: it only looks, and of a window that is none it answers none.
    let window = unsafe { GetAncestor(named, GA_ROOT) };
    let mut process = 0;
    // SAFETY: `process` is written to. Of a window that is none it stays 0.
    unsafe { GetWindowThreadProcessId(window, Some(&mut process)) };
    (process == std::process::id()).then_some(window)
}

/// Whether another program's window is in front, or none. This program may not have
/// heard of it yet.
pub fn is_another_in_front() -> bool {
    in_front().is_none()
}

/// Whether `window` has the keyboard: it is in front, and not put away.
#[expect(
    unsafe_code,
    reason = "which window is in front is the system's to say"
)]
pub fn is_in_front(window: HWND) -> bool {
    // SAFETY: it only looks.
    in_front() == Some(window) && !unsafe { IsIconic(window) }.as_bool()
}

/// Has the page in the WebView of `controller` hear the keys, whose window has the
/// keyboard already. It is called on the thread that made the WebView.
#[expect(unsafe_code, reason = "WebView2 is COM")]
pub fn page_hears(controller: &ICoreWebView2Controller) -> io::Result<()> {
    // SAFETY: the controller is held.
    unsafe { controller.MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC) }?;
    Ok(())
}

/// Has `tells` called each time that the program's own `window` is made the active
/// one or is so no more, or comes to the front as what it was behind another program:
/// its frame alone is told so then. It is called on the thread that has the window, and
/// so is `tells`, while the system is at it yet: what `is_in_front` says counts after
/// that.
#[expect(unsafe_code, reason = "Win32 is C")]
pub fn changes_front(window: HWND, tells: impl Fn() + 'static) -> io::Result<()> {
    let key = window.0 as isize;
    TELLS.with_borrow_mut(|all| all.insert(key, Rc::new(tells)));
    // SAFETY: the window is this thread's, and `hears` is there for as long as
    // the program is.
    if unsafe { SetWindowSubclass(window, Some(hears), THIS, 0) }.as_bool() {
        return Ok(());
    }
    let why = io::Error::last_os_error();
    TELLS.with_borrow_mut(|all| all.remove(&key));
    Err(why)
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
    let key = window.0 as isize;
    match message {
        WM_ACTIVATE | WM_NCACTIVATE => {
            eprintln!(
                "TRACE   window {:?} hears {message:#x} {:#x}",
                window.0, with.0
            );
            if let Some(tells) = TELLS.with_borrow(|all| all.get(&key).cloned()) {
                tells();
            }
        }
        WM_NCDESTROY => {
            TELLS.with_borrow_mut(|all| all.remove(&key));
            // SAFETY: it is this thread's window, and is there until it returns.
            let _ = unsafe { RemoveWindowSubclass(window, Some(hears), this) };
        }
        _ => {}
    }
    // SAFETY: it is what Windows called this with.
    unsafe { DefSubclassProc(window, message, with, of) }
}
