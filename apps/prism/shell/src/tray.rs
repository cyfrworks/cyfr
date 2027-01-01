// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The app's picture, by which it is seen while its window is closed: beside the
//! clock of Windows, and in the panel of a Linux desktop that has a place for it.
//! A Mac has the Dock for that, and plain GNOME has nothing.
//!
//! It is there unless its person wants no app that goes on. A press on it opens the
//! app, and its menu has that and *Quit CYFR*. It has a dot while
//! something waits: where the window is closed, Windows has no button to lay the
//! number over, and a Linux dock may have none.

#[cfg(windows)]
mod clock;
#[cfg(target_os = "linux")]
mod panel;

#[cfg(windows)]
use clock as its;
#[cfg(target_os = "linux")]
use panel as its;
use std::sync::atomic::{AtomicBool, Ordering};

use prism_host::system::page::Seen;
use tauri::{AppHandle, Manager as _};

use crate::Shell;
#[cfg(not(target_os = "macos"))]
use tauri::{image::Image, include_image};

#[cfg(not(target_os = "macos"))]
const TITLE: &str = "CYFR";
#[cfg(not(target_os = "macos"))]
const OPEN: &str = "Open CYFR";
#[cfg(not(target_os = "macos"))]
const QUIT: &str = "Quit CYFR";

/// The picture, without the dot and with it. It is drawn by `icons/tray/draw.mjs`,
/// for a Linux panel as large as one on a fine screen has it.
#[cfg(windows)]
const PICTURES: [Image<'static>; 2] = [
    include_image!("icons/tray/plain-32.png"),
    include_image!("icons/tray/waits-32.png"),
];
#[cfg(target_os = "linux")]
const PICTURES: [Image<'static>; 2] = [
    include_image!("icons/tray/plain-64.png"),
    include_image!("icons/tray/waits-64.png"),
];

/// Has the picture be there from now wherever there is a place for it, or not any
/// more.
pub fn stands(app: &AppHandle, is: bool) {
    #[cfg(not(target_os = "macos"))]
    its::stands(app, is);
    #[cfg(target_os = "macos")]
    if is {
        tells(app);
    }
}

/// What has the picture have its dot: something new or a card that waits, and what
/// CYFR itself asks.
static IS_NEW: AtomicBool = AtomicBool::new(false);
static IS_ASKED: AtomicBool = AtomicBool::new(false);

/// Something is new at a home or a card waits, or nothing is so.
pub fn waits(app: &AppHandle, is: bool) {
    IS_NEW.store(is, Ordering::Release);
    dots(app);
}

/// CYFR itself asks something of its person, or nothing any more.
pub(crate) fn asks(app: &AppHandle, is: bool) {
    IS_ASKED.store(is, Ordering::Release);
    dots(app);
}

fn dots(app: &AppHandle) {
    let is = [&IS_NEW, &IS_ASKED]
        .iter()
        .any(|it| it.load(Ordering::Acquire));
    #[cfg(not(target_os = "macos"))]
    its::waits(app, is);
    #[cfg(target_os = "macos")]
    let _ = (app, is);
}

/// The window of `label` is closed before it is known where the app would be seen.
/// Answers whether it stays for that. It is closed again then.
#[cfg(target_os = "linux")]
pub(crate) fn is_awaited(app: &AppHandle, label: &str) -> bool {
    its::is_awaited(app, label)
}

/// Where the app is seen while it has no window, by the system's word of now.
pub fn seen(app: &AppHandle) -> Seen {
    #[cfg(not(target_os = "macos"))]
    return its::seen(app);
    #[cfg(target_os = "macos")]
    {
        let _ = app;
        Seen::Dock
    }
}

/// Tells the host where that is, which is another now: whether the app goes on may
/// hang on it. The wall's tries have windows and no host.
fn tells(app: &AppHandle) {
    let (app, seen) = (app.clone(), seen(app));
    tauri::async_runtime::spawn(async move {
        if let Some(shell) = app.try_state::<Shell>() {
            shell.with(|homes, now| homes.is_seen(seen, now));
        }
    });
}
