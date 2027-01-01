// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Everything that happens to the windows is a turn of the thread that has them:
//! their person's press, a close, a card, a window that is made, goes or comes back,
//! and a window's own word that it has the keyboard.
//!
//! They come in the order in which they happened, from whichever thread, and one is
//! over before the next begins. Each finds first who has the keyboard now
//! (`whose::settles`), then asks what is to be seen (`sees`), and does that. Nothing
//! else makes, hides or brings a window, or writes down who has the keyboard:
//! whatever does takes a `Turn`, and there is none but here.

use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::Instant;

use tauri::AppHandle;

use super::whose;
use crate::shell::held;

/// The thread of the windows, for as long as one thing is done.
pub struct Turn<'a> {
    app: &'a AppHandle,
}

impl Turn<'_> {
    pub fn app(&self) -> &AppHandle {
        self.app
    }
}

/// What is done in one.
pub(crate) type Does = Box<dyn FnOnce(&Turn<'_>) + Send>;

/// What waits for its turn, in its order.
pub(super) struct Line<T> {
    waits: VecDeque<T>,
    is_on: bool,
}

impl<T> Line<T> {
    pub(super) const fn new() -> Self {
        Self {
            waits: VecDeque::new(),
            is_on: false,
        }
    }

    pub(super) fn comes(&mut self, next: T) {
        self.waits.push_back(next);
    }

    /// The next, which is on from now. There is none in the midst of another.
    pub(super) fn begins(&mut self) -> Option<T> {
        let next = (!self.is_on).then(|| self.waits.pop_front()).flatten();
        self.is_on |= next.is_some();
        next
    }

    pub(super) fn ends(&mut self) {
        self.is_on = false;
    }
}

/// What is done as their person pressed, in its order: they are on their way, then
/// comes what the host makes of it, and once its windows are there they are brought.
/// Nothing is, where it `leads` nowhere.
pub(crate) fn led<T>(pressed: T, acts: Vec<T>, leads: bool, brings: T) -> impl Iterator<Item = T> {
    let brings = leads.then_some(brings);
    std::iter::once(pressed).chain(acts).chain(brings)
}

/// One that waits, and whether it is a window's own word of the keyboard.
static LINE: Mutex<Line<(bool, Does)>> = Mutex::new(Line::new());

/// It is over, however it ends.
struct On;

impl Drop for On {
    fn drop(&mut self) {
        held(&LINE).ends();
    }
}

/// Has `does` done after all that happened so far. On the thread of the windows that
/// is at once, and in the midst of a turn after that.
pub fn then(app: &AppHandle, does: impl FnOnce(&Turn<'_>) + Send + 'static) {
    comes(app, false, Box::new(does));
}

/// The same for what a window says of the keyboard.
pub(super) fn is_told(app: &AppHandle, does: impl FnOnce(&Turn<'_>) + Send + 'static) {
    comes(app, true, Box::new(does));
}

fn comes(app: &AppHandle, is_told: bool, does: Does) {
    held(&LINE).comes((is_told, does));
    let its = app.clone();
    let _ = app.run_on_main_thread(move || goes_on(&its));
}

/// The same at `at`.
pub(super) fn later(app: &AppHandle, at: Instant, does: impl FnOnce(&Turn<'_>) + Send + 'static) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep_until(at.into()).await;
        then(&app, does);
    });
}

/// The same for what the system waits for, on the thread of the windows: it is done
/// by the time that this returns. In the midst of a turn it is a part of that.
pub fn at_once<T>(app: &AppHandle, does: impl FnOnce(&Turn<'_>) -> T) -> T {
    goes_on(app);
    let mut is_within = true;
    {
        let mut line = held(&LINE);
        std::mem::swap(&mut line.is_on, &mut is_within);
    }
    let turn = Turn { app };
    if is_within {
        return does(&turn);
    }
    let on = On;
    let came = takes(&turn, false, does);
    drop(on);
    goes_on(app);
    came
}

fn goes_on(app: &AppHandle) {
    loop {
        let next = held(&LINE).begins();
        let Some((is_told, does)) = next else {
            return;
        };
        let _on = On;
        takes(&Turn { app }, is_told, does);
    }
}

fn takes<T>(turn: &Turn<'_>, is_told: bool, does: impl FnOnce(&Turn<'_>) -> T) -> T {
    whose::settles(turn, !is_told);
    let came = does(turn);
    whose::settles(turn, false);
    came
}
