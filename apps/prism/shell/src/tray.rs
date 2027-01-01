// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The app's picture, by which it is seen while its window is closed: beside the
//! clock of Windows, and in the panel of a Linux desktop that has a place for it.
//! A Mac has the Dock for that, and plain GNOME has nothing.
//!
//! It is there for as long as the app is to go on without its window. A press on
//! it opens the app, and its menu has that and *Quit CYFR*. It has a dot while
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
use prism_host::system::page::Seen;
use tauri::AppHandle;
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

/// Has the picture be there from now, or not any more.
pub fn stands(app: &AppHandle, is: bool) {
    #[cfg(not(target_os = "macos"))]
    its::stands(app, is);
    #[cfg(target_os = "macos")]
    let _ = (app, is);
}

/// Something waits for its person, or nothing does.
pub fn waits(app: &AppHandle, is: bool) {
    #[cfg(not(target_os = "macos"))]
    its::waits(app, is);
    #[cfg(target_os = "macos")]
    let _ = (app, is);
}

/// Where the app is seen while it has no window. None where it would be by nothing
/// that its person knows of: the app is not to go on then.
pub fn seen(app: &AppHandle) -> Option<Seen> {
    #[cfg(not(target_os = "macos"))]
    return its::seen(app);
    #[cfg(target_os = "macos")]
    {
        let _ = app;
        Some(Seen::Dock)
    }
}
