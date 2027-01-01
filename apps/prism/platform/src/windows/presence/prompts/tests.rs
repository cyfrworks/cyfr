// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The windows here are the test's own and are handed in. None is a prompt, and
//! none of the desktop's is looked for.

use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::Duration;

use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DispatchMessageW, IsWindow, MSG, PM_REMOVE, PeekMessageW, WINDOW_STYLE,
    WS_CHILD, WS_EX_NOACTIVATE, WS_POPUP, WS_VISIBLE,
};
use windows::core::HSTRING;

use super::*;

const CYFRS: &str = "Sign “Store this credential” in CYFR";
const ANOTHERS: &str = "Open the vault of another program";

/// Puts up windows as prompts are: each called as all of them are, with what it
/// says inside. They are of a thread that hears what they are told. None takes
/// the front, which other tests are to find with another program.
struct Desktop {
    asks: Sender<&'static str>,
    told: Receiver<isize>,
    _one: MutexGuard<'static, ()>,
}

/// One question is seen to at a time (`question::Line`), so one thread reads at a
/// time. Where several ask for what reads a screen at once, Windows refuses some.
static ONE: Mutex<()> = Mutex::new(());

impl Desktop {
    #[expect(unsafe_code, reason = "windows have no safe way in")]
    #[expect(
        clippy::disallowed_methods,
        reason = "the windows' own thread, which ends with the test"
    )]
    fn new() -> Self {
        let one = ONE.lock().unwrap_or_else(PoisonError::into_inner);
        let (asks, asked) = channel();
        let (tells, told) = channel();
        thread::spawn(move || {
            let mut message = MSG::default();
            loop {
                match asked.recv_timeout(Duration::from_millis(5)) {
                    Ok(says) => tells.send(prompt(says)).unwrap(),
                    Err(RecvTimeoutError::Disconnected) => return,
                    Err(RecvTimeoutError::Timeout) => {}
                }
                // SAFETY: `message` is written to.
                while unsafe { PeekMessageW(&mut message, None, 0, 0, PM_REMOVE) }.as_bool() {
                    // SAFETY: it is a message this thread was just handed.
                    unsafe { DispatchMessageW(&message) };
                }
            }
        });
        Self {
            asks,
            told,
            _one: one,
        }
    }

    fn shows(&self, says: &'static str) -> HWND {
        self.asks.send(says).unwrap();
        HWND(self.told.recv().unwrap() as *mut _)
    }
}

fn prompt(says: &str) -> isize {
    let whole = window("Windows Security", WS_POPUP | WS_VISIBLE, None);
    window(says, WS_CHILD | WS_VISIBLE, Some(whole));
    whole.0 as isize
}

#[expect(unsafe_code, reason = "a window has no safe way in")]
fn window(called: &str, style: WINDOW_STYLE, of: Option<HWND>) -> HWND {
    let (behind, class) = (WS_EX_NOACTIVATE, w!("STATIC"));
    let (called, none) = (HSTRING::from(called), None);
    // SAFETY: the class is Windows' own, and nothing is handed on to it.
    unsafe {
        CreateWindowExW(
            behind, class, &called, style, 0, 0, 200, 40, of, none, None, None,
        )
    }
    .unwrap()
}

/// Which of `these` are there still, once what they were told has come to them.
#[expect(unsafe_code, reason = "a window has no safe way in")]
fn stay<const N: usize>(these: [HWND; N]) -> [bool; N] {
    thread::sleep(Duration::from_millis(200));
    // SAFETY: it only looks.
    these.map(|it| unsafe { IsWindow(Some(it)) }.as_bool())
}

/// Its person went back to CYFR's prompt, or to the other: the one that was
/// pressed last lies on top, and comes first.
#[test]
fn whichever_lies_on_top_cyfrs_own_is_closed() {
    let desktop = Desktop::new();
    for is_cyfrs_on_top in [true, false] {
        let [own, other] = [CYFRS, ANOTHERS].map(|it| desktop.shows(it));
        let these = match is_cyfrs_on_top {
            true => [own, other],
            false => [other, own],
        };
        closes_of(these.into_iter(), CYFRS);
        assert_eq!(stay([own, other]), [false, true]);
    }
}

/// The other program asked first, and CYFR's own is not there yet, or does not
/// say yet what it asks: nothing is closed in its place.
#[test]
fn nothing_is_closed_in_the_place_of_one_that_is_still_to_come() {
    let desktop = Desktop::new();
    let [other, silent] = [ANOTHERS, ""].map(|it| desktop.shows(it));
    closes_of([silent, other].into_iter(), CYFRS);
    assert_eq!(stay([other, silent]), [true; 2]);
    let own = desktop.shows(CYFRS);
    closes_of([own, silent, other].into_iter(), CYFRS);
    assert_eq!(stay([own, other, silent]), [false, true, true]);
}

/// Windows asks again in another window after a PIN that was wrong.
#[test]
fn a_window_that_comes_in_the_place_of_one_is_closed_too() {
    let desktop = Desktop::new();
    let other = desktop.shows(ANOTHERS);
    for _ in 0..2 {
        let own = desktop.shows(CYFRS);
        closes_of([own, other].into_iter(), CYFRS);
        assert_eq!(stay([own, other]), [false, true]);
    }
    // One that is gone by now is no reason to close another.
    let gone = desktop.shows(CYFRS);
    closes_of([gone].into_iter(), CYFRS);
    assert_eq!(stay([gone]), [false]);
    closes_of([gone, other].into_iter(), CYFRS);
    assert_eq!(stay([other]), [true]);
}
