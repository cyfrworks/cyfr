// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::cell::Cell;
use std::future::{pending, ready};
use std::pin::pin;
use std::task::{Context, Waker};

use prism_host::outside::SystemClock;
use prism_host::testkit::wait_for;
use windows::Win32::Foundation::LRESULT;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, PostQuitMessage, RegisterClassW,
    SetForegroundWindow, WINDOW_EX_STYLE, WM_DESTROY, WNDCLASSW, WS_POPUP, WS_VISIBLE,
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

/// Stands in for a prompt of Hello's: a window of that kind, which is there for
/// as long as nobody tells it to close.
#[expect(unsafe_code, reason = "a window has no safe way in")]
fn stands_in() -> IAsyncOperation<Came> {
    unsafe extern "system" fn hears(
        window: HWND,
        message: u32,
        what: WPARAM,
        more: LPARAM,
    ) -> LRESULT {
        if message == WM_DESTROY {
            // SAFETY: it ends the loop of the thread that has the window.
            unsafe { PostQuitMessage(0) };
        }
        // SAFETY: it is what Windows handed over.
        unsafe { DefWindowProcW(window, message, what, more) }
    }
    let class = WNDCLASSW {
        lpfnWndProc: Some(hears),
        lpszClassName: PROMPT,
        ..WNDCLASSW::default()
    };
    // SAFETY: both of what it points to last as long as the program. One that
    // is there already stays.
    unsafe { RegisterClassW(&class) };
    IAsyncOperation::spawn(|| {
        let (plain, none) = (WINDOW_EX_STYLE::default(), None);
        // SAFETY: nothing is handed on to it.
        unsafe {
            CreateWindowExW(
                plain, PROMPT, None, WS_POPUP, 0, 0, 0, 0, none, None, None, None,
            )
        }?;
        messages();
        Ok(Came::Canceled)
    })
}

/// Waits until `is_so`, and no longer than a prompt could take.
fn until(what: &str, is_so: impl Fn() -> bool) {
    let over = (0..200).any(|_| {
        sleep(AGAIN);
        is_so()
    });
    assert!(over, "never: {what}");
}

#[test]
fn a_prompt_that_is_taken_back_closes_and_no_other_does() {
    let is_over = |it: &IAsyncOperation<Came>| it.Status() != Ok(AsyncStatus::Started);
    let before = stands_in();
    until("the one before", || prompts().count() == 1);
    let others = prompts().collect::<Vec<_>>();

    // It is taken back while its window is still to come.
    let asked = IAsyncOperation::spawn(|| {
        sleep(4 * AGAIN);
        stands_in().join()
    });
    takes_away(asked.clone(), others.clone());
    until("the end of the one that is taken back", || is_over(&asked));
    assert_eq!(asked.GetResults(), Ok(Came::Canceled));
    assert!(!is_over(&before), "it is another's");

    // One that is over takes none away that comes after it.
    takes_away(asked, others.clone());
    let after = stands_in();
    until("the one after", || prompts().count() == 2);
    sleep(4 * AGAIN);
    assert!(!is_over(&after), "it was asked anew");

    // Of two that came since it was asked, the first is its own.
    let later = stands_in();
    until("a later one", || prompts().count() == 3);
    takes_away(after.clone(), others.clone());
    until("the end of the one after", || is_over(&after));
    sleep(4 * AGAIN);
    assert!(!is_over(&later), "it is another's, or was asked anew");

    takes_away(later.clone(), others);
    until("the end of the later one", || is_over(&later));
    takes_away(before.clone(), Vec::new());
    until("the end of the one before", || is_over(&before));
}

/// Only what Windows calls verified is a person.
#[test]
fn each_answer_of_windows_is_told_for_what_it_is() {
    for (came, is) in [
        (Came::Verified, Ok(())),
        (Came::Canceled, Err(PresenceError::Cancelled)),
        (Came::RetriesExhausted, Err(PresenceError::LockedOut)),
        (Came::DeviceBusy, Err(PresenceError::Failed)),
        (Came::DeviceNotPresent, Err(PresenceError::Unavailable)),
        (Came::NotConfiguredForUser, Err(PresenceError::Unavailable)),
        (Came::DisabledByPolicy, Err(PresenceError::Unavailable)),
        (Came(99), Err(PresenceError::Unavailable)),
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
