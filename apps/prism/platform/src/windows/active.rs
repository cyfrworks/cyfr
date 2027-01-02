// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which of the program's windows its person is at, by Windows' own word, and
//! that the page in it hears them.

use std::cell::{OnceCell, RefCell};
use std::collections::BTreeMap;
use std::io;
use std::rc::Rc;
use std::sync::mpsc;
use std::thread;

use webview2_com::Microsoft::Web::WebView2::Win32::{
    COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC, ICoreWebView2Controller,
};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook};
use windows::Win32::UI::Shell::{DefSubclassProc, RemoveWindowSubclass, SetWindowSubclass};
use windows::Win32::UI::WindowsAndMessaging::{
    EVENT_SYSTEM_FOREGROUND, GA_ROOT, GetAncestor, GetForegroundWindow, GetWindowThreadProcessId,
    IsIconic, WINEVENT_OUTOFCONTEXT, WM_ACTIVATE, WM_NCACTIVATE, WM_NCDESTROY,
};

use super::lock::messages;

/// What tells this from whatever else hears the window's messages.
const THIS: usize = 0x6163_7476;

thread_local! {
    /// By the window that each is for.
    static TELLS: RefCell<BTreeMap<isize, Rc<dyn Fn()>>> = const { RefCell::new(BTreeMap::new()) };
    /// Who hears that another program's is in front. It is the one thread's alone.
    static GOES: OnceCell<Box<dyn Fn()>> = const { OnceCell::new() };
}

/// The window in front, where it is this program's own.
#[expect(unsafe_code, reason = "the window in front has no safe way in")]
pub(super) fn in_front() -> Option<HWND> {
    // SAFETY: it takes nothing.
    own(unsafe { GetForegroundWindow() })
}

/// The program's own window that Windows means by the one it `named` as in front. As
/// Narrator presses, that is for a moment the engine's window within it, which is of
/// another process.
#[expect(unsafe_code, reason = "whose a window is has no safe way in")]
fn own(named: HWND) -> Option<HWND> {
    // SAFETY: it only looks, and of a window that is none it answers none.
    let window = unsafe { GetAncestor(named, GA_ROOT) };
    let mut process = 0;
    // SAFETY: `process` is written to. Of a window that is none it stays 0.
    unsafe { GetWindowThreadProcessId(window, Some(&mut process)) };
    (process == std::process::id()).then_some(window)
}

/// Whether another program's window is in front, or none. This program may not have
/// heard of it yet.
#[expect(unsafe_code, reason = "a trial")]
pub fn is_another_in_front() -> bool {
    let is = in_front().is_none();
    if is {
        // SAFETY: it takes nothing.
        let named = unsafe { GetForegroundWindow() };
        crate::trace(&format!("ASKED: another in front, {}", told_of(named)));
    }
    is
}

#[expect(unsafe_code, reason = "a trial")]
fn told_of(named: HWND) -> String {
    let (mut kind, mut process) = ([0_u16; 100], 0);
    // SAFETY: both are written to.
    let (many, root) = unsafe {
        GetWindowThreadProcessId(named, Some(&mut process));
        (windows::Win32::UI::WindowsAndMessaging::GetClassNameW(named, &mut kind), GetAncestor(named, GA_ROOT))
    };
    format!("{:?} root {:?} {} of {process}, this is {}", named.0, root.0, String::from_utf16_lossy(&kind[..many.max(0) as usize]), std::process::id())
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

/// Has `goes` called as soon as another program's window comes to the front, however
/// soon that is away again. The thread that has the windows hears of it once it is done
/// with all that waits there, which may be a press that came after it. So this has a
/// thread of its own, for as long as the program does.
#[expect(unsafe_code, reason = "Win32 is C")]
#[expect(
    clippy::disallowed_methods,
    reason = "the messages' own thread, which lasts for as long as the program does"
)]
pub fn goes_from_front(goes: impl Fn() + Send + 'static) -> io::Result<()> {
    let (tell, told) = mpsc::channel();
    thread::spawn(move || {
        GOES.with(|it| {
            it.get_or_init(|| Box::new(goes));
        });
        let (only, how) = (EVENT_SYSTEM_FOREGROUND, WINEVENT_OUTOFCONTEXT);
        // SAFETY: `fronts` is there for as long as the program is, and is called on this
        // thread, which hands on what it is sent.
        let hook = unsafe { SetWinEventHook(only, only, None, Some(fronts), 0, 0, how) };
        let is_begun = !hook.is_invalid();
        let why = io::Error::last_os_error();
        let _ = tell.send(if is_begun { Ok(()) } else { Err(why) });
        if is_begun {
            messages();
        }
    });
    told.recv().map_err(io::Error::other)?
}

/// Windows says that `named` is in front now. One that is gone by then was another's.
#[expect(unsafe_code, reason = "Win32 is C, and calls it by its own rules")]
unsafe extern "system" fn fronts(
    _: HWINEVENTHOOK,
    _: u32,
    named: HWND,
    _: i32,
    _: i32,
    _: u32,
    _: u32,
) {
    crate::trace(&format!("HOOK: {}{}", if own(named).is_none() { "another, " } else { "" }, told_of(named)));
    if own(named).is_none() {
        // Of a thread that ends there is nobody left to tell.
        let _ = GOES.try_with(|it| it.get().map(|goes| goes()));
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
    let key = window.0 as isize;
    match message {
        WM_ACTIVATE | WM_NCACTIVATE => {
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
