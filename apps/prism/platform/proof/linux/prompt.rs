// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether the person is there, as polkit asks them.

use std::future::poll_fn;
use std::sync::atomic::{AtomicBool, Ordering};
use std::task::Poll;
use std::thread;
use std::time::Duration;

use ed25519_dalek::{Verifier as _, VerifyingKey};
use prism_host::keys::{Attended, ConfirmRecord, Presence, PresenceError, PresenceKind};
use prism_host::prima::identity::grammar::Home;
use prism_host::testkit::{confirm_signing, face_of};

use crate::person::{Computer, PASSWORD, Window, attempt, sh, step, until};

/// Lets everybody do what the app has polkit ask for, and asks nobody.
const RULE: &str = "polkit.addRule(function(action) { \
    if (action.id == \\\"run.cyfr.app.sign\\\") return polkit.Result.YES; });";

pub fn proof(computer: &Computer) {
    println!("The person's presence");
    let app = computer.starts();
    let presence = &*app.platform.presence;
    let holder = &app.platform.holder;
    let key = holder.create_pending(&attempt()).unwrap();
    holder.adopt().unwrap();
    let home = Home::parse("https://alice.example").unwrap();
    let record = ConfirmRecord::read(&confirm_signing(&home, "Store", 1), &home).unwrap();

    step("whoever types their password is there, and the change is signed");
    assert_eq!(presence.available(), PresenceKind::DeviceCredential);
    let came = meanwhile(presence, &record, || {
        computer.answers(Window::POLKIT, PASSWORD);
    });
    let signature = holder.sign_confirmation(came.unwrap(), &record).unwrap();
    let key = VerifyingKey::from_bytes(&key.0).unwrap();
    let signature = ed25519_dalek::Signature::from_bytes(&signature.0);
    assert!(key.verify(&record.message(), &signature).is_ok());

    step("each is asked anew, and one who puts it off is not there");
    let came = meanwhile(presence, &record, || {
        computer.answers(Window::POLKIT, "Escape");
    });
    assert_eq!(came.err(), Some(PresenceError::Cancelled));

    step("a prompt that is let go of goes away");
    let is_over = AtomicBool::new(false);
    thread::scope(|scope| {
        let prompt = scope.spawn(|| prompted(presence, &record, &is_over));
        until("the window", || Window::POLKIT.is_up());
        is_over.store(true, Ordering::Release);
        assert!(prompt.join().unwrap().is_none());
    });
    until("the window is gone", || !Window::POLKIT.is_up());

    step("where a rule lets everybody through, nobody is there");
    let rule = "/etc/polkit-1/rules.d/00-everybody.rules";
    sh(&format!("echo \"{RULE}\" | sudo tee {rule}"));
    until("the rule is in force", || {
        presence.available() == PresenceKind::None
    });
    let came = meanwhile(presence, &record, || ());
    assert_eq!(came.err(), Some(PresenceError::Unavailable));
    sh(&format!("sudo rm {rule}"));
    until("the rule is gone", || {
        presence.available() == PresenceKind::DeviceCredential
    });

    step("nor is anybody where the desktop has no window for it");
    sh("systemctl --user stop polkit-window");
    let came = meanwhile(presence, &record, || ());
    assert_eq!(came.err(), Some(PresenceError::Unavailable));

    holder.destroy_device().unwrap();
}

/// What the prompt for `record` comes to while the person `does` something.
fn meanwhile(
    presence: &dyn Presence,
    record: &ConfirmRecord,
    does: impl FnOnce(),
) -> Result<Attended, PresenceError> {
    let is_over = AtomicBool::new(false);
    thread::scope(|scope| {
        let prompt = scope.spawn(|| prompted(presence, record, &is_over));
        does();
        prompt.join().unwrap().unwrap()
    })
}

/// What it comes to, or none once it `is_over`, when it is let go of.
fn prompted(
    presence: &dyn Presence,
    record: &ConfirmRecord,
    is_over: &AtomicBool,
) -> Option<Result<Attended, PresenceError>> {
    let face = face_of(record, 1);
    zbus::block_on(async {
        let mut confirm = presence.confirm(&face);
        poll_fn(|cx| {
            if is_over.load(Ordering::Acquire) {
                return Poll::Ready(None);
            }
            thread::sleep(Duration::from_millis(5));
            cx.waker().wake_by_ref();
            confirm.as_mut().poll(cx).map(Some)
        })
        .await
    })
}
