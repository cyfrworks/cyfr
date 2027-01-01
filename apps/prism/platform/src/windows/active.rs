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
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::UI::Shell::{DefSubclassProc, RemoveWindowSubclass, SetWindowSubclass};
use windows::Win32::UI::WindowsAndMessaging::{
    GUI_INMENUMODE, GUI_POPUPMENUMODE, GUI_SYSTEMMENUMODE, GUITHREADINFO, GUITHREADINFO_FLAGS,
    GetForegroundWindow, GetGUIThreadInfo, IsIconic, WM_ACTIVATE, WM_NCDESTROY,
};

/// What tells this from whatever else hears the window's messages.
const THIS: usize = 0x6163_7476;

thread_local! {
    /// By the window that each is for.
    static TELLS: RefCell<BTreeMap<isize, Rc<dyn Fn()>>> = const { RefCell::new(BTreeMap::new()) };
}

/// Whether `window` has the keyboard: it is in front, and not put away.
#[expect(
    unsafe_code,
    reason = "which window is in front is the system's to say"
)]
pub fn is_in_front(window: HWND) -> bool {
    // SAFETY: it only looks.
    let front = unsafe { GetForegroundWindow() };
    // SAFETY: as above.
    front == window && !unsafe { IsIconic(window) }.as_bool()
}

/// Whether a menu of this thread's windows has the keys: the one in the bar, one at a
/// name, or the one that Windows has for each window. The window under it is in front
/// all the while.
#[expect(unsafe_code, reason = "which menu is open is the system's to say")]
pub fn is_in_menu() -> bool {
    let mut thread = GUITHREADINFO {
        cbSize: size_of::<GUITHREADINFO>() as u32,
        ..Default::default()
    };
    // SAFETY: it takes nothing.
    let this = unsafe { GetCurrentThreadId() };
    // SAFETY: there is room for what is written, and `thread` says how much.
    let asked = unsafe { GetGUIThreadInfo(this, &raw mut thread) };
    let menus = GUI_INMENUMODE | GUI_POPUPMENUMODE | GUI_SYSTEMMENUMODE;
    asked.is_ok() && thread.flags & menus != GUITHREADINFO_FLAGS(0)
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
/// one or is so no more. It is called on the thread that has the window, and so is
/// `tells`, while the system is at it yet: what `is_in_front` says counts after that.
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
        WM_ACTIVATE => {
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
