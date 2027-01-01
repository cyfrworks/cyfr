// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A computer that has none of the services: the program says so, holds no key
//! and signs nothing.

use std::env;
use std::process::Command;
use std::sync::Arc;

use prism_host::app::NAME;
use prism_host::keys::{HolderError, PresenceKind};
use prism_host::lock::DeviceState;
use prism_host::outside::SystemClock;

use crate::person::{attempt, step};

/// What this program is told where it runs with neither bus.
pub const NOTHING: &str = "nothing";

pub fn proof() {
    println!("A computer without any of it");
    step("has no key made, is locked and has nobody to ask, and says why");
    let mut program = Command::new(env::current_exe().unwrap());
    let nowhere = "unix:path=/nowhere";
    let program = program
        .arg(NOTHING)
        .env("DBUS_SESSION_BUS_ADDRESS", nowhere)
        .env("DBUS_SYSTEM_BUS_ADDRESS", nowhere);
    assert!(program.status().unwrap().success());
}

pub fn holds() {
    let folder = env::temp_dir().join(NAME);
    let platform = prism_platform::open(&folder, Arc::new(SystemClock::start()));
    let refused = platform.watch.watch(Box::new(|_| ())).unwrap_err();
    assert!(refused.0.contains("login manager"), "{refused}");
    assert_eq!(platform.watch.state(), DeviceState::Unknown);
    let made = platform.holder.create_pending(&attempt());
    assert_eq!(made, Err(HolderError::Unavailable));
    assert_eq!(platform.holder.key(), None);
    assert_eq!(platform.presence.available(), PresenceKind::None);
}
