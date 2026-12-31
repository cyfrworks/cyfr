// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The lock of the person's session at the screen, the switch to another
//! person's, and the Mac's sleep (`swift/Screen.swift`).

use std::sync::OnceLock;

use prism_host::lock::{DeviceState, LockWatch, WatchError};

type On = Box<dyn Fn(DeviceState) + Send + Sync>;

#[expect(unsafe_code, reason = "AppKit is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_screen_state() -> i32;
    safe fn prism_screen_watch(changed: extern "C" fn());
}

/// Whom the system's notices are passed to. A program has one screen.
static ON: OnceLock<On> = OnceLock::new();

extern "C" fn changed() {
    if let Some(on) = ON.get() {
        on(Screen.state());
    }
}

pub struct Screen;

impl LockWatch for Screen {
    fn state(&self) -> DeviceState {
        match prism_screen_state() {
            1 => DeviceState::Unlocked,
            2 => DeviceState::Locked,
            3 => DeviceState::Suspended,
            _ => DeviceState::Unknown,
        }
    }

    fn watch(&self, on: On) -> Result<(), WatchError> {
        let refused = |why: &str| Err(WatchError(why.to_owned()));
        if self.state() == DeviceState::Unknown {
            return refused("the program was started outside of a session at the screen");
        }
        if ON.set(on).is_err() {
            return refused("it is watched already");
        }
        prism_screen_watch(changed);
        Ok(())
    }
}
