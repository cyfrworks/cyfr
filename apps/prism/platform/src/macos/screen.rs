// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The lock of the person's session at the screen, the switch to another
//! person's, and the Mac's sleep (`swift/Screen.swift`).

use std::sync::OnceLock;
use std::sync::atomic::{AtomicI32, Ordering};

use prism_host::lock::{DeviceState, LockWatch, WatchError};

type On = Box<dyn Fn(DeviceState) + Send + Sync>;

#[expect(unsafe_code, reason = "AppKit is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_screen_state() -> i32;
    safe fn prism_screen_watch(changed: extern "C" fn());
}

/// Whom the system's notices are passed to. A program has one screen.
static ON: OnceLock<On> = OnceLock::new();

/// What they were told last.
static TOLD: AtomicI32 = AtomicI32::new(0);

fn read(state: i32) -> DeviceState {
    match state {
        1 => DeviceState::Unlocked,
        2 => DeviceState::Locked,
        3 => DeviceState::Suspended,
        _ => DeviceState::Unknown,
    }
}

/// The state may be another. Nothing is held while anybody is told.
extern "C" fn changed() {
    let state = prism_screen_state();
    if TOLD.swap(state, Ordering::AcqRel) != state
        && let Some(on) = ON.get()
    {
        on(read(state));
    }
}

pub struct Screen;

impl LockWatch for Screen {
    fn state(&self) -> DeviceState {
        read(prism_screen_state())
    }

    fn watch(&self, on: On) -> Result<(), WatchError> {
        TOLD.store(prism_screen_state(), Ordering::Release);
        ON.set(on)
            .map_err(|_| WatchError("it is watched already".to_owned()))?;
        prism_screen_watch(changed);
        Ok(())
    }
}
