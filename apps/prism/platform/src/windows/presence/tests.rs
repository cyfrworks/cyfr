// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::cell::Cell;
use std::future::{pending, ready};
use std::pin::pin;
use std::task::{Context, Waker};

use prism_host::outside::SystemClock;
use prism_host::testkit::wait_for;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, SetForegroundWindow, WINDOW_EX_STYLE, WS_POPUP, WS_VISIBLE,
};
use windows::core::w;

use super::*;

#[test]
fn a_prompt_nobody_waits_for_any_more_is_taken_away() {
    let taken = Cell::new(0);
    let take_away = || taken.set(taken.get() + 1);
    {
        let mut waits = pin!(or_taken_away(pending::<()>(), take_away));
        let mut context = Context::from_waker(Waker::noop());
        assert!(waits.as_mut().poll(&mut context).is_pending());
        assert_eq!(taken.get(), 0, "it is up for as long as somebody waits");
    }
    assert_eq!(taken.get(), 1);
    assert_eq!(wait_for(or_taken_away(ready(7), take_away)), 7);
}

/// Only what Windows calls verified is a person.
#[test]
fn each_answer_of_windows_is_told_for_what_it_is() {
    type Came = UserConsentVerificationResult;
    for (came, is) in [
        (Came::Verified, Ok(())),
        (Came::Canceled, Err(PresenceError::Cancelled)),
        (Came::RetriesExhausted, Err(PresenceError::LockedOut)),
        (Came::DeviceBusy, Err(PresenceError::Failed)),
        (Came::DeviceNotPresent, Err(PresenceError::Unavailable)),
        (Came::NotConfiguredForUser, Err(PresenceError::Unavailable)),
        (Came::DisabledByPolicy, Err(PresenceError::Unavailable)),
        (
            UserConsentVerificationResult(99),
            Err(PresenceError::Unavailable),
        ),
    ] {
        assert_eq!(told(came), is, "{came:?}");
    }
}

#[test]
fn nobody_is_asked_who_is_in_another_program() {
    assert!(in_front().is_none(), "a test has no window");
    let asked = wait_for(asked("Store this credential"));
    assert_eq!(asked, Err(PresenceError::Cancelled));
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
    let prompt = over(
        window,
        "Sign",
        UserConsentVerifier::RequestVerificationAsync,
    );
    let came = prompt.unwrap().join().unwrap();
    assert_eq!(told(came), Err(PresenceError::Unavailable), "{came:?}");
    // SAFETY: as above.
    unsafe { DestroyWindow(window) }.unwrap();
}
