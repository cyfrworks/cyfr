// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows: the framework's own picture beside the clock. The framework holds it
//! for as long as it is there, and puts it there again as the taskbar is started
//! anew.

use std::sync::atomic::{AtomicBool, Ordering};

use prism_host::system::page::Seen;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Rect};

use super::{OPEN, PICTURES, QUIT, TITLE};
use crate::{menu, windows};

static WAITS: AtomicBool = AtomicBool::new(false);

fn picture() -> tauri::image::Image<'static> {
    PICTURES[usize::from(WAITS.load(Ordering::Acquire))].clone()
}

pub(super) fn stands(app: &AppHandle, is: bool) {
    let app = app.clone();
    let _ = app.clone().run_on_main_thread(move || {
        if is {
            gives(&app);
        } else {
            app.remove_tray_by_id(TITLE);
        }
        super::tells(&app);
    });
}

/// Puts it there, in the place of the one before.
fn gives(app: &AppHandle) {
    app.remove_tray_by_id(TITLE);
    if let Err(why) = make(app) {
        eprintln!("there is no picture beside the clock: {why}");
    }
}

fn make(app: &AppHandle) -> tauri::Result<()> {
    let open = MenuItem::with_id(app, menu::OPEN, OPEN, true, None::<&str>)?;
    let quit = MenuItem::with_id(app, menu::QUIT, QUIT, true, None::<&str>)?;
    TrayIconBuilder::with_id(TITLE)
        .icon(picture())
        .tooltip(TITLE)
        .menu(&Menu::with_items(app, &[&open, &quit])?)
        .show_menu_on_left_click(false)
        .on_tray_icon_event(|its, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                windows::comes(its.app_handle(), None);
            }
        })
        .build(app)?;
    Ok(())
}

pub(super) fn waits(app: &AppHandle, is: bool) {
    if WAITS.swap(is, Ordering::AcqRel) == is {
        return;
    }
    let app = app.clone();
    let _ = app.clone().run_on_main_thread(move || {
        if let Some(made) = app.tray_by_id(TITLE) {
            let _ = made.set_icon(Some(picture()));
        }
    });
}

/// By what Windows says. A taskbar that is busy as it is started anew may not take
/// the picture, and is given it once more then.
pub(super) fn seen(app: &AppHandle) -> Seen {
    if app.tray_by_id(TITLE).is_some() && at(app).is_none() {
        gives(app);
    }
    at(app).map_or(Seen::Nowhere, |_| Seen::Clock)
}

/// Where the picture is, or the arrow that it is under.
fn at(app: &AppHandle) -> Option<Rect> {
    app.tray_by_id(TITLE)?.rect().ok()?
}
