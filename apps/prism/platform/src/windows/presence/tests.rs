// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prism_host::outside::SystemClock;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, SetForegroundWindow, WINDOW_EX_STYLE, WS_POPUP, WS_VISIBLE,
};
use windows::core::w;

use super::question::Desk as _;
use super::*;

#[test]
fn nobody_is_asked_who_is_in_another_program() {
    assert!(in_front().is_none(), "a test has no window");
    let asked = Desktop.asks("Sign “Store this credential” in CYFR");
    assert_eq!(asked.err(), Some(PresenceError::Cancelled));
}

/// Windows is asked over a window for real, and says that it cannot ask.
#[test]
#[ignore = "takes the focus, and has a machine with Windows Hello ask its person"]
#[expect(unsafe_code, reason = "a window has no safe way in")]
fn a_machine_without_hello_says_so_over_a_window() {
    let hello = Hello(Arc::new(SystemClock::start()));
    assert_eq!(hello.available(), PresenceKind::None);
    // SAFETY: the class is Windows' own, and nothing is handed on to it.
    let window = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            w!("STATIC"),
            w!("CYFR"),
            WS_POPUP | WS_VISIBLE,
            0,
            0,
            200,
            200,
            None,
            None,
            None,
            None,
        )
    }
    .unwrap();
    // SAFETY: it is this thread's own window.
    let is_in_front = unsafe { SetForegroundWindow(window) }.as_bool();
    assert_eq!(in_front(), is_in_front.then_some(window));
    let came = over(window, "Sign").unwrap().join().unwrap();
    let is_none = [Came::DeviceNotPresent, Came::NotConfiguredForUser].contains(&came);
    assert!(is_none, "{came:?}");
    // SAFETY: as above.
    unsafe { DestroyWindow(window) }.unwrap();
}
