// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::time::Duration;

use windows::Win32::Foundation::{HANDLE, WAIT_ABANDONED, WAIT_OBJECT_0};
use windows::Win32::System::Threading::{CreateMutexW, ReleaseMutex, WaitForSingleObject};
use windows::core::{Owned, PCWSTR, w};

/// What the installer calls it (`package/windows/place.nsh`).
const NAME: PCWSTR = w!("Local\\cyfr-installs");

/// For as long as it is held, no installer and no uninstaller of CYFR's changes
/// anything, nor does another app that starts. It is dropped on the thread that has
/// it.
pub struct Alone(Owned<HANDLE>);

/// Waits `within` that time until nobody else has it.
#[expect(unsafe_code, reason = "Win32 is C")]
pub fn alone(within: Duration) -> Option<Alone> {
    // SAFETY: the name is a constant with an end.
    let lock = unsafe { CreateMutexW(None, false, NAME) }.ok()?;
    // SAFETY: the handle is nobody else's.
    let lock = unsafe { Owned::new(lock) };
    let within = u32::try_from(within.as_millis()).ok()?;
    // SAFETY: the handle is there until `lock` is dropped.
    let waited = unsafe { WaitForSingleObject(*lock, within) };
    // One that was stopped while it had it left it so.
    [WAIT_OBJECT_0, WAIT_ABANDONED]
        .contains(&waited)
        .then(|| Alone(lock))
}

impl Drop for Alone {
    #[expect(unsafe_code, reason = "Win32 is C")]
    fn drop(&mut self) {
        // SAFETY: this thread has it, and the handle is there still.
        let _ = unsafe { ReleaseMutex(*self.0) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_has_it_at_a_time() {
        // The lock is a thread's, and not this program's.
        let another = || {
            std::thread::scope(|all| all.spawn(|| alone(Duration::ZERO).is_some()).join()).unwrap()
        };
        let one = alone(Duration::ZERO).expect("nobody has it");
        assert!(!another());
        drop(one);
        assert!(another());
        // Whoever ends with it has given it back.
        std::thread::scope(|all| all.spawn(|| std::mem::forget(alone(Duration::ZERO))).join())
            .unwrap();
        assert!(another());
    }

    #[test]
    fn the_installer_calls_it_so() {
        let installer = include_str!("../../../package/windows/place.nsh");
        // SAFETY: it is a constant with an end.
        #[expect(unsafe_code, reason = "a text of Win32's")]
        let name = unsafe { NAME.to_string() }.unwrap();
        assert!(installer.contains(&format!("t \"{name}\"")));
    }
}
