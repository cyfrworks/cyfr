// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::sync::mpsc::Receiver;
use std::time::Duration;

use windows::Win32::System::Shutdown::LockWorkStation;
use windows::Win32::UI::WindowsAndMessaging::{FindWindowExW, SendMessageW};

use super::*;

/// The one watch of the process, and what it tells.
fn watched() -> (Watch, Receiver<DeviceState>) {
    let (tell, told) = mpsc::channel();
    let watch = Watch::default();
    watch
        .watch(Box::new(move |state| tell.send(state).unwrap()))
        .unwrap();
    (watch, told)
}

/// The machine is told to sleep and to wake by the messages Windows sends.
/// Whatever the session says meanwhile, the device is suspended.
#[test]
fn a_device_is_suspended_from_before_its_sleep_until_it_is_awake() {
    let (watch, told) = watched();
    let awake = watch.state();
    assert_eq!(awake, session());
    // SAFETY: the class is a constant, and no window is given but the parent
    // of those that nobody sees.
    let window = unsafe { FindWindowExW(Some(HWND_MESSAGE), None, CLASS, None) }.unwrap();
    let power = |what: u32| {
        // SAFETY: it is this program's window, and the message carries no
        // more than a number.
        unsafe { SendMessageW(window, WM_POWERBROADCAST, Some(WPARAM(what as usize)), None) };
    };
    power(PBT_APMSUSPEND);
    assert_eq!(watch.state(), DeviceState::Suspended);
    assert_eq!(told.try_recv(), Ok(DeviceState::Suspended));
    // It is told once, and a change of the session wakes nobody.
    power(PBT_APMSUSPEND);
    // SAFETY: as above.
    unsafe { SendMessageW(window, WM_WTSSESSION_CHANGE, None, None) };
    assert_eq!(watch.state(), DeviceState::Suspended);
    assert!(told.try_recv().is_err());
    power(PBT_APMRESUMEAUTOMATIC);
    assert_eq!(watch.state(), awake);
    assert_eq!(told.try_recv(), Ok(awake));
}

/// It leaves the screen locked, so it is run by name alone.
#[test]
#[ignore = "locks the screen of whoever runs it"]
fn a_screen_that_is_locked_locks_the_device() {
    let (watch, told) = watched();
    assert_eq!(watch.state(), DeviceState::Unlocked);
    // SAFETY: it takes nothing.
    unsafe { LockWorkStation() }.unwrap();
    let state = told.recv_timeout(Duration::from_secs(20));
    assert_eq!(state, Ok(DeviceState::Locked));
    assert_eq!(watch.state(), DeviceState::Locked);
}
