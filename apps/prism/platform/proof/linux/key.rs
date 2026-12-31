// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device's key, in the keyring.

use prism_host::keys::{HolderError, HolderKind};
use prism_host::lock::DeviceState;

use crate::person::{Computer, PASSWORD, Window, attempt, sh, step, until};

/// A password for a keyring that is to be made, typed twice and sent.
const FIRST: &str = "l o v e l a c e Tab l o v e l a c e Return";

pub fn proof(computer: &Computer) {
    println!("The device's key");
    let app = computer.starts();
    let holder = &app.platform.holder;

    step("there is none before one is made");
    assert_eq!(holder.kind(), HolderKind::Software);
    assert_eq!(app.platform.watch.state(), DeviceState::Unlocked);
    assert_eq!(holder.key(), None);
    assert_eq!(holder.adopt(), Err(HolderError::Absent));
    assert_eq!(holder.destroy_pending(), Err(HolderError::Absent));
    assert_eq!(holder.destroy_device(), Err(HolderError::Absent));

    step("a pending one is the device's once it is adopted, and signs then");
    let one = holder.create_pending(&attempt()).unwrap();
    assert_eq!(holder.key(), None);
    assert_eq!(app.signs_by(&one), Err(HolderError::Absent));
    holder.adopt().unwrap();
    assert_eq!(holder.key(), Some(one));
    assert_eq!(app.signs_by(&one), Ok(true));

    step("another is pending beside it, and goes without it");
    let other = holder.create_pending(&attempt()).unwrap();
    assert_ne!(other, one);
    assert_eq!(app.signs_by(&one), Ok(true));
    holder.destroy_pending().unwrap();
    assert_eq!(holder.adopt(), Err(HolderError::Absent));
    assert_eq!(app.signs_by(&one), Ok(true));

    step("one that is made anew takes the place of the last");
    let last = holder.create_pending(&attempt()).unwrap();
    let newest = holder.create_pending(&attempt()).unwrap();
    assert_ne!(last, newest);
    holder.adopt().unwrap();
    assert_eq!(app.signs_by(&newest), Ok(true));
    assert_eq!(app.signs_by(&last), Ok(false));

    step("it is there at the next start");
    let again = computer.starts();
    assert_eq!(again.platform.holder.key(), Some(newest));
    assert_eq!(again.signs_by(&newest), Ok(true));

    step("a keyring that is locked locks the device, and asks nobody by itself");
    app.told();
    computer.locks_the_keyring();
    app.is(DeviceState::Locked);
    assert_eq!(app.signs_by(&newest), Err(HolderError::Locked));
    assert!(!Window::KEYRING.is_up());

    step("at a start it asks for its password in a window of its own");
    let started = computer.starts();
    until("it is locked from the start", || {
        started.platform.watch.state() == DeviceState::Locked
    });
    assert_eq!(started.platform.holder.key(), Some(newest));
    computer.answers(Window::KEYRING, "Escape");
    assert_eq!(started.signs_by(&newest), Err(HolderError::Locked));

    step("and again when a key is to be made, which waits for nobody");
    let made = started.platform.holder.create_pending(&attempt());
    assert_eq!(made, Err(HolderError::Locked));
    computer.answers(Window::KEYRING, PASSWORD);
    app.is(DeviceState::Unlocked);
    assert_eq!(started.signs_by(&newest), Ok(true));

    step("once destroyed it is gone, and signs nothing");
    holder.destroy_device().unwrap();
    assert_eq!(holder.key(), None);
    assert_eq!(app.signs_by(&newest), Err(HolderError::Absent));

    step("where there is no keyring yet, its window makes the first");
    // The next one is started as soon as this one is gone.
    sh("rm ~/.local/share/keyrings/*; systemctl --user stop keyring");
    until("another keeps none", || {
        holder.create_pending(&attempt()) == Err(HolderError::Locked)
    });
    computer.answers(Window::KEYRING, FIRST);
    until("a key is made", || {
        holder.create_pending(&attempt()).is_ok()
    });
    holder.adopt().unwrap();
    assert!(holder.key().is_some());
}
