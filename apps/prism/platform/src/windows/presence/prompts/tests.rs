// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::sync::mpsc::channel;
use std::thread;

use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, DispatchMessageW, MSG, PM_REMOVE, PeekMessageW,
    WINDOW_EX_STYLE, WINDOW_STYLE, WS_CHILD, WS_POPUP, WS_VISIBLE,
};
use windows::core::HSTRING;

use super::*;

#[expect(unsafe_code, reason = "a window has no safe way in")]
fn window(called: &str, style: WINDOW_STYLE, of: Option<HWND>) -> HWND {
    let (plain, class) = (WINDOW_EX_STYLE::default(), w!("STATIC"));
    let (called, none) = (HSTRING::from(called), None);
    // SAFETY: the class is Windows' own, and nothing is handed on to it.
    unsafe {
        CreateWindowExW(
            plain, class, &called, style, 0, 0, 200, 40, of, none, None, None,
        )
    }
    .unwrap()
}

/// None of these is a prompt, and nobody is told to close: what a window says
/// is read here, whoever's it is.
#[test]
#[expect(unsafe_code, reason = "a window has no safe way in")]
#[expect(
    clippy::disallowed_methods,
    reason = "windows are of a thread, which has to hear what they are asked"
)]
fn a_window_is_known_by_what_it_says_in_it() {
    const SAID: &str = "Sign “Store this credential” in CYFR";
    let (tells, told) = channel();
    let (ends, ended) = channel::<()>();
    let has = thread::spawn(move || {
        let of = |says| {
            let whole = window("Windows Security", WS_POPUP | WS_VISIBLE, None);
            window(says, WS_CHILD | WS_VISIBLE, Some(whole));
            whole.0 as isize
        };
        let all = [of(SAID), of("Sign “Open a link” in CYFR"), of("")];
        tells.send(all).unwrap();
        let mut message = MSG::default();
        while ended.try_recv().is_err() {
            // SAFETY: `message` is written to.
            while unsafe { PeekMessageW(&mut message, None, 0, 0, PM_REMOVE) }.as_bool() {
                // SAFETY: it is a message this thread was just handed.
                unsafe { DispatchMessageW(&message) };
            }
            thread::sleep(std::time::Duration::from_millis(5));
        }
        for it in all {
            // SAFETY: it is this thread's own window.
            unsafe { DestroyWindow(HWND(it as *mut _)) }.unwrap();
        }
    });
    let all = told.recv().unwrap();
    let reads = Reads::out(SAID).unwrap();
    let says = || all.map(|it| reads.says(HWND(it as *mut _)));
    assert_eq!(says(), [true, false, false]);
    ends.send(()).unwrap();
    has.join().unwrap();
    assert_eq!(says(), [false; 3], "they are gone");
}
