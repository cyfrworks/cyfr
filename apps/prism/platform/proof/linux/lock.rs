// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device's lock, as its login manager has it.

use std::thread;
use std::time::Duration;

use prism_host::keys::HolderError;
use prism_host::lock::DeviceState;

use crate::locker::Locker;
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

    step("whoever is slow to be told holds no lock back");
    let slow = computer.starts_and(|_| thread::sleep(Duration::from_secs(2)));
    computer.desktop_says_locked(true);
    until("it is telling", || slow.told() == [DeviceState::Locked]);
    computer.desktop_says_locked(false);
    assert_eq!(slow.signs_by(&key), Ok(true));
    computer.desktop_says_locked(true);
    assert_eq!(slow.platform.watch.state(), DeviceState::Locked);
    assert_eq!(slow.signs_by(&key), Err(HolderError::Locked));
    computer.desktop_says_locked(false);
    // One that came and went as they were told of the last is told too.
    until("it is telling again", || {
        slow.told() == [DeviceState::Unlocked]
    });
    computer.desktop_says_locked(true);
    computer.desktop_says_locked(false);
    let both = [DeviceState::Locked, DeviceState::Unlocked];
    thread::sleep(Duration::from_secs(4));
    assert_eq!(slow.told(), both);

    step("and where they fall over, nothing is signed any more");
    let falls = computer.starts_and(|_| panic!("whoever is told falls over, as they should here"));
    assert_eq!(falls.signs_by(&key), Ok(true));
    computer.desktop_says_locked(true);
    computer.desktop_says_locked(false);
    until("nothing is known", || {
        falls.platform.watch.state() == DeviceState::Unknown
    });
    assert_eq!(falls.signs_by(&key), Err(HolderError::Locked));

    step("nobody else locks it or unlocks it by saying so");
    app.is(DeviceState::Unlocked);
    app.told();
    for member in ["Lock", "NameOwnerChanged"] {
        computer.eve_says(member);
    }
    computer.login_manager("Lock");
    app.is(DeviceState::Locked);
    assert_eq!(app.told(), [DeviceState::Locked]);
    computer.eve_says("Unlock");
    thread::sleep(Duration::from_millis(300));
    assert_eq!(app.platform.watch.state(), DeviceState::Locked);
    computer.login_manager("Unlock");
    app.is(DeviceState::Unlocked);

    step("a desktop's own locker is asked where it tells the login manager nothing");
    for name in ["cinnamon", "mate", "xfce"] {
        app.told();
        let locker = Locker::starts(name);
        assert_eq!(app.platform.watch.state(), DeviceState::Unlocked);
        locker.is_in_front(true);
        app.is(DeviceState::Locked);
        assert_eq!(app.signs_by(&key), Err(HolderError::Locked));
        locker.is_in_front(false);
        app.is(DeviceState::Unlocked);
    }

    step("a login manager that does not answer is asked until it does");
    sh("sudo pkill -STOP -x systemd-logind");
    assert_eq!(app.platform.watch.state(), DeviceState::Unknown);
    assert_eq!(app.signs_by(&key), Err(HolderError::Locked));
    sh("sudo pkill -CONT -x systemd-logind");
    assert_eq!(app.platform.watch.state(), DeviceState::Unlocked);

    step("started where there is no screen, it still sees the desktop's lock");
    computer.desktop_says_locked(true);
    assert_eq!(computer.elsewhere(), "Locked");
    computer.desktop_says_locked(false);
    assert_eq!(computer.elsewhere(), "Unlocked");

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
    until("it is waited for again", is_waited_for);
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
