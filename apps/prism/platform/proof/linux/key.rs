// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device's key, in the keyring.

use std::fs::{self, File};
use std::process::Command;
use std::time::Duration;
use std::{env, thread};

use prism_host::app::NAME;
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
    assert_eq!(computer.kept(), 2);
    holder.adopt().unwrap();
    assert_eq!(computer.kept(), 1);
    assert_eq!(app.signs_by(&newest), Ok(true));
    assert_eq!(app.signs_by(&last), Ok(false));

    step("it is there at the next start");
    let again = computer.starts();
    assert_eq!(again.platform.holder.key(), Some(newest));
    assert_eq!(again.signs_by(&newest), Ok(true));

    step("a keyring that is locked locks the device, and asks nobody by itself");
    app.told();
    computer.locks_the_keyring();
    app.is(DeviceState::KeyLocked);
    assert_eq!(app.signs_by(&newest), Err(HolderError::Locked));
    assert!(!Window::KEYRING.is_up());

    step("at a start it asks for its password in a window of its own");
    let started = computer.starts();
    until("it is locked from the start", || {
        started.platform.watch.state() == DeviceState::KeyLocked
    });
    assert_eq!(started.platform.holder.key(), Some(newest));
    computer.answers(Window::KEYRING, "Escape");
    assert_eq!(started.signs_by(&newest), Err(HolderError::Locked));

    step("whoever put it off is asked again when the host says so");
    computer.is_asked(|| started.platform.holder.asks_to_open());
    computer.answers(Window::KEYRING, "Escape");
    assert_eq!(started.platform.watch.state(), DeviceState::KeyLocked);

    step("and again when a key is to be made, which waits for nobody");
    computer.is_asked(|| {
        let made = started.platform.holder.create_pending(&attempt());
        assert_eq!(made, Err(HolderError::Locked));
    });
    computer.answers(Window::KEYRING, PASSWORD);
    app.is(DeviceState::Unlocked);
    assert_eq!(started.signs_by(&newest), Ok(true));

    step("whoever asks which key it is has no seed opened, and one that signs has");
    computer.desktop_says_locked(true);
    let asks = heard(|| assert_eq!(holder.key(), Some(newest)));
    assert!(!contains(&asks, b"GetSecret") && contains(&asks, b"SearchItems"));
    // GNOME's keyring may answer the first question of each visit amiss.
    let first = |name: &[u8]| place(&asks, name).unwrap();
    assert!(first(b"ReadAlias") < first(b"SearchItems"));
    let refused = heard(|| assert_eq!(app.signs_by(&newest), Err(HolderError::Locked)));
    assert!(!contains(&refused, b"GetSecret"));
    computer.desktop_says_locked(false);
    app.is(DeviceState::Unlocked);

    step("no seed passes over the bus as it is, and nobody reads the program's memory");
    let signs = heard(|| assert_eq!(app.signs_by(&newest), Ok(true)));
    let named = prism_host::prima::b64::encode_url(&newest.0);
    // One name in 64 begins with a dash, and is no option.
    let lookup = format!("secret-tool lookup -- application {NAME} key {named}");
    let seed = Command::new("sh")
        .args(["-c", &lookup])
        .output()
        .unwrap()
        .stdout;
    assert_eq!(seed.len(), 32);
    assert!(contains(&signs, b"GetSecret") && !contains(&signs, &seed));
    let memory = format!("cat /proc/{}/environ", std::process::id());
    let read = Command::new("sh").args(["-c", &memory]).output().unwrap();
    assert!(
        !read.status.success(),
        "another program of ada's reads this one's"
    );

    step("a lock that comes while the keyring takes its time stops the signature");
    let keyring = sh("pgrep -o -x -u ada gnome-keyring-d");
    sh(&format!("kill -STOP {keyring}"));
    thread::scope(|scope| {
        let signs = scope.spawn(|| app.signs_by(&newest));
        thread::sleep(Duration::from_millis(500));
        computer.desktop_says_locked(true);
        sh(&format!("kill -CONT {keyring}"));
        assert_eq!(signs.join().unwrap(), Err(HolderError::Locked));
    });
    computer.desktop_says_locked(false);
    app.is(DeviceState::Unlocked);
    assert_eq!(app.signs_by(&newest), Ok(true));

    step("one that a locked keyring does not let go is the device's still");
    computer.locks_the_keyring();
    app.is(DeviceState::KeyLocked);
    assert_eq!(holder.destroy_device(), Err(HolderError::Locked));
    assert_eq!(holder.key(), Some(newest));
    holder.asks_to_open();
    computer.answers(Window::KEYRING, PASSWORD);
    app.is(DeviceState::Unlocked);
    assert_eq!(app.signs_by(&newest), Ok(true));

    step("once destroyed it is gone, and signs nothing");
    holder.destroy_device().unwrap();
    assert_eq!(holder.key(), None);
    assert!(computer.kept() == 0 && !computer.has_a_record());
    assert_eq!(app.signs_by(&newest), Err(HolderError::Absent));

    step("and so is one that its person took from the keyring themselves");
    holder.create_pending(&attempt()).unwrap();
    holder.adopt().unwrap();
    sh(&format!("secret-tool clear application {NAME}"));
    assert_eq!(holder.destroy_device(), Err(HolderError::Absent));
    assert!(!computer.has_a_record());

    step("one that is let go while the keyring is locked is deleted once that is open");
    holder.create_pending(&attempt()).unwrap();
    holder.adopt().unwrap();
    holder.create_pending(&attempt()).unwrap();
    let another = format!("secret-tool store --label another application {NAME} key another");
    sh(&format!("printf another | {another}"));
    computer.locks_the_keyring();
    app.is(DeviceState::KeyLocked);
    holder.disown_device();
    assert_eq!(holder.destroy_pending(), Err(HolderError::Locked));
    assert_eq!(holder.key(), None);
    holder.clears();
    holder.asks_to_open();
    computer.answers(Window::KEYRING, PASSWORD);
    app.is(DeviceState::Unlocked);
    assert_eq!(computer.kept(), 3);
    computer.starts().platform.holder.clears();
    assert_eq!(
        computer.kept(),
        1,
        "one that no file names is not the app's to delete"
    );
    sh(&format!("secret-tool clear application {NAME}"));

    step("where there is no keyring yet, its window makes the first");
    // The next one is started as soon as this one is gone.
    sh("rm ~/.local/share/keyrings/*; systemctl --user stop keyring");
    let makes = || holder.create_pending(&attempt());
    until("another keeps none", || makes() == Err(HolderError::Locked));
    computer.answers(Window::KEYRING, "Escape");
    // GNOME's keyring makes nothing of one window in some three hundred, and
    // tells the app that its person put it off. They have it ask again.
    until("a key is made", || {
        if Window::KEYRING.is_up() {
            computer.answers(Window::KEYRING, FIRST);
        }
        makes().is_ok()
    });
    holder.adopt().unwrap();
    assert!(holder.key().is_some());
}

/// All that passes over the person's bus while `does` goes on.
fn heard(does: impl FnOnce()) -> Vec<u8> {
    let into = env::temp_dir().join("heard");
    let file = File::create(&into).unwrap();
    let mut monitor = Command::new("dbus-monitor")
        .args(["--session", "--binary"])
        .stdout(file)
        .spawn()
        .unwrap();
    // It has said something once it hears.
    until("the bus is heard", || {
        fs::metadata(&into).unwrap().len() > 0
    });
    does();
    // What was said last is written by then.
    thread::sleep(Duration::from_millis(300));
    monitor.kill().unwrap();
    monitor.wait().unwrap();
    fs::read(into).unwrap()
}

fn contains(all: &[u8], part: &[u8]) -> bool {
    place(all, part).is_some()
}

/// Where the first `part` of `all` is.
fn place(all: &[u8], part: &[u8]) -> Option<usize> {
    all.windows(part.len()).position(|it| it == part)
}
