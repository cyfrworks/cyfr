// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device's lock, as its login manager has it.

use prism_host::keys::HolderError;
use prism_host::lock::DeviceState;

use crate::person::{Computer, attempt, sh, step, until};

pub fn proof(computer: &Computer) {
    println!("The device's lock");
    let app = computer.starts();
    let key = app.platform.holder.create_pending(&attempt()).unwrap();
    app.platform.holder.adopt().unwrap();
    assert_eq!(app.signs_by(&key), Ok(true));

    step("a desktop that says it is locked is, until it says that it is not");
    computer.desktop_says_locked(true);
    app.is(DeviceState::Locked);
    assert_eq!(app.signs_by(&key), Err(HolderError::Locked));
    computer.desktop_says_locked(false);
    app.is(DeviceState::Unlocked);
    assert_eq!(app.signs_by(&key), Ok(true));

    step("a session that is asked to lock is locked at once");
    computer.login_manager("Lock");
    app.is(DeviceState::Locked);
    assert_eq!(app.signs_by(&key), Err(HolderError::Locked));
    computer.login_manager("Unlock");
    app.is(DeviceState::Unlocked);

    step("and until its desktop has locked and been unlocked");
    computer.login_manager("Lock");
    app.is(DeviceState::Locked);
    app.told();
    computer.desktop_says_locked(true);
    computer.desktop_says_locked(false);
    app.is(DeviceState::Unlocked);
    assert_eq!(app.told(), [DeviceState::Unlocked]);

    step("another person at the screen locks it");
    sh("sudo systemctl start session@eve");
    app.is(DeviceState::Locked);
    assert_eq!(app.signs_by(&key), Err(HolderError::Locked));
    computer.login_manager("Activate");
    app.is(DeviceState::Unlocked);
    sh("sudo systemctl stop session@eve");

    step("the computer sleeps once the app knows of it, and no sooner");
    app.told();
    assert!(is_waited_for());
    sh("sudo systemctl suspend");
    app.is(DeviceState::Suspended);
    until("it is waited for no more", || !is_waited_for());
    assert_eq!(app.signs_by(&key), Err(HolderError::Locked));
    app.is(DeviceState::Unlocked);
    assert!(is_waited_for());
    assert_eq!(app.told(), [DeviceState::Suspended, DeviceState::Unlocked]);

    step("a desktop that locked for the sleep is locked after it");
    sh("sudo systemctl suspend");
    app.is(DeviceState::Suspended);
    computer.desktop_says_locked(true);
    app.is(DeviceState::Locked);
    computer.desktop_says_locked(false);
    app.is(DeviceState::Unlocked);

    step("a login manager that starts again is watched as before");
    sh("sudo systemctl restart systemd-logind");
    until("it is waited for again", is_waited_for);
    app.is(DeviceState::Unlocked);
    computer.desktop_says_locked(true);
    app.is(DeviceState::Locked);
    computer.desktop_says_locked(false);
    app.is(DeviceState::Unlocked);

    step("a session that ends signs nothing more");
    sh("sudo systemctl stop session@ada");
    app.is(DeviceState::Unknown);
    assert_eq!(app.signs_by(&key), Err(HolderError::Locked));
}

/// Whether the login manager waits for the app before the computer sleeps.
fn is_waited_for() -> bool {
    let what = "$1 == \"CYFR\" && $6 == \"sleep\" && $NF == \"delay\"";
    !sh(&format!(
        "systemd-inhibit --list --no-legend | awk '{what}'"
    ))
    .is_empty()
}
