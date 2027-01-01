// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The Mac's own notices, and the number at the icon in the Dock
//! (`swift/Notice.swift`).

use std::sync::OnceLock;

type Pressed = extern "C" fn(u64);

#[expect(unsafe_code, reason = "UserNotifications is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_notices_hear(pressed: Pressed);
    fn prism_notice_give(
        place: u64,
        title: *const u8,
        title_length: usize,
        says: *const u8,
        says_length: usize,
    );
    safe fn prism_notice_take_back(place: u64);
    safe fn prism_notices_clear();
    safe fn prism_icon_count(count: u64);
}

static TELLS: OnceLock<Box<dyn Fn(u64) + Send + Sync>> = OnceLock::new();

extern "C" fn pressed(place: u64) {
    if let Some(tells) = TELLS.get() {
        tells(place);
    }
}

/// Has `tells` told the place of each notice that is pressed. It is called
/// once, on the main thread.
pub fn hears(tells: impl Fn(u64) + Send + Sync + 'static) {
    if TELLS.set(Box::new(tells)).is_ok() {
        prism_notices_hear(pressed);
    }
}

/// Gives the notice of `place`, in the place of the one before that had it.
/// Where the Mac's person wants none there is none.
#[expect(unsafe_code, reason = "UserNotifications is Swift's to call here")]
pub fn gives(place: u64, title: &str, says: &str) {
    // SAFETY: it reads the bytes of both before it returns.
    unsafe {
        prism_notice_give(
            place,
            title.as_ptr(),
            title.len(),
            says.as_ptr(),
            says.len(),
        );
    }
}

pub fn takes_back(place: u64) {
    prism_notice_take_back(place);
}

/// Takes every one back, as the program ends.
pub fn clears() {
    prism_notices_clear();
}

/// Has the icon say `count`, and nothing where it is none. It is called on the
/// main thread.
pub fn counts(count: u64) {
    prism_icon_count(count);
}
