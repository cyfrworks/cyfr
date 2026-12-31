// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::sync::Mutex;
use std::sync::mpsc::Receiver;
use std::time::Duration;

use windows::Win32::System::Shutdown::LockWorkStation;
use windows::Win32::UI::WindowsAndMessaging::{FindWindowExW, SendMessageW, WTS_SESSION_UNLOCK};

use super::*;

/// What `watch` tells from now on.
fn told_by(watch: &Watch) -> Receiver<DeviceState> {
    let (tell, told) = mpsc::channel();
    let on = Box::new(move |state| tell.send(state).unwrap());
    watch.watch(on).unwrap();
    told
}

/// A session that says what a test has it say.
static SAYS: Mutex<DeviceState> = Mutex::new(DeviceState::Unlocked);

/// The watch's window is sent what Windows sends it, over a session that is
/// played: the one test that has such a window.
#[test]
#[expect(unsafe_code, reason = "a window has no safe way in")]
fn a_device_is_as_its_session_is_unless_it_sleeps() {
    use DeviceState::{Locked, Suspended, Unknown, Unlocked};
    let says = |state| *SAYS.lock().unwrap() = state;
    let watch = Watch {
        session: || *SAYS.lock().unwrap(),
        ..Watch::default()
    };
    let told = told_by(&watch);
    // SAFETY: the names are constants, and no window is given but the parent
    // of those that nobody sees.
    let window = unsafe { FindWindowExW(Some(HWND_MESSAGE), None, CLASS, NAME) }.unwrap();
    let sends = |message, what: u32| {
        // SAFETY: it is this program's window, and the message carries no more
        // than a number.
        unsafe { SendMessageW(window, message, Some(WPARAM(what as usize)), None) };
        told.try_iter().collect::<Vec<_>>()
    };
    let session = |what| sends(WM_WTSSESSION_CHANGE, what);
    let power = |what| sends(WM_POWERBROADCAST, what);
    let comes = |state| {
        let after = Duration::from_millis(u64::from(ASKS_AFTER_MS) * 5);
        assert_eq!(told.recv_timeout(after), Ok(state));
        assert_eq!(watch.state(), state);
    };

    // It is asked at the call, before any message has come.
    says(Locked);
    assert_eq!(watch.state(), Locked);
    assert_eq!(session(WTS_SESSION_LOCK), [Locked]);
    says(Unlocked);
    assert_eq!(session(WTS_SESSION_UNLOCK), [Unlocked]);
    assert_eq!(
        session(WTS_SESSION_LOCK),
        [Locked, Unlocked],
        "one that is over"
    );

    // It sleeps from before the sleep until a moment after the wake, whatever
    // the session says meanwhile, and is told once.
    assert_eq!(power(PBT_APMSUSPEND), [Suspended]);
    assert_eq!(power(PBT_APMSUSPEND), []);
    assert_eq!(session(WTS_SESSION_UNLOCK), []);
    assert_eq!(power(PBT_APMRESUMEAUTOMATIC), []);
    assert_eq!(watch.state(), Suspended);
    says(Locked);
    comes(Locked);

    // One that wakes for a moment and sleeps again is asleep.
    power(PBT_APMSUSPEND);
    power(PBT_APMRESUMEAUTOMATIC);
    power(PBT_APMSUSPEND);
    let long = Duration::from_millis(u64::from(ASKS_AFTER_MS) + 500);
    assert!(told.recv_timeout(long).is_err());
    assert_eq!(watch.state(), Suspended);

    // A session that does not say how it stands is asked until it does.
    says(Unknown);
    power(PBT_APMRESUMEAUTOMATIC);
    comes(Unknown);
    says(Unlocked);
    comes(Unlocked);
}

#[test]
fn a_watch_whose_thread_ends_is_asleep() {
    let is_asleep = Arc::<AtomicBool>::default();
    drop(Hears {
        window: HWND::default(),
        is_asleep: is_asleep.clone(),
        session: || DeviceState::Unlocked,
        last: Cell::new(DeviceState::Unlocked),
        on: Box::new(|_| ()),
    });
    assert_eq!(
        state(&is_asleep, || DeviceState::Unlocked),
        DeviceState::Suspended
    );
}

/// It leaves the screen locked, so it is run by name alone.
#[test]
#[ignore = "locks the screen of whoever runs it"]
#[expect(unsafe_code, reason = "a screen has no safe way to be locked")]
fn a_screen_that_is_locked_locks_the_device() {
    let watch = Watch::default();
    let told = told_by(&watch);
    assert_eq!(watch.state(), DeviceState::Unlocked);
    // SAFETY: it takes nothing.
    unsafe { LockWorkStation() }.unwrap();
    let state = told.recv_timeout(Duration::from_secs(20));
    assert_eq!(state, Ok(DeviceState::Locked));
    assert_eq!(watch.state(), DeviceState::Locked);
}
