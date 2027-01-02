// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Everything that happens to the windows is a turn of the thread that has them:
//! their person's press, a close, a card, a window that is made, goes or comes back,
//! and a window's own word that it has the keyboard.
//!
//! They come in the order in which they happened, from whichever thread, and one is
//! over before the next begins. Each finds first who has the keyboard now
//! (`whose::settles`), then asks what is to be seen (`sees`), and does that. As a
//! window loses it nobody knows yet whether another of CYFR's takes it: all else waits
//! the moment until the windows have said so. Nothing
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
    /// Each with whether it is a word of who has the keyboard.
    waits: VecDeque<(bool, T)>,
    is_on: bool,
}

impl<T> Line<T> {
    pub(super) const fn new() -> Self {
        Self {
            waits: VecDeque::new(),
            is_on: false,
        }
    }

    pub(super) fn comes(&mut self, is_word: bool, next: T) {
        self.waits.push_back((is_word, next));
    }

    /// The next, which is on from now. There is none in the midst of another. While
    /// it `is_open` who has the keyboard, all else waits for the word of that.
    pub(super) fn begins(&mut self, is_open: bool) -> Option<T> {
        if self.is_on {
            return None;
        }
        let nth = self.waits.iter().position(|(is, _)| *is || !is_open)?;
        self.is_on = true;
        self.waits.remove(nth).map(|(_, next)| next)
    }

    pub(super) fn ends(&mut self) {
        self.is_on = false;
    }

    #[cfg(test)]
    pub(super) fn is_done(&self) -> bool {
        self.waits.is_empty() && !self.is_on
    }
}

/// What is done as their person pressed, in its order: they are on their way, then
/// comes what the host makes of it, and once its windows are there they are brought.
/// Nothing is, where it `leads` nowhere.
pub(crate) fn led<T>(pressed: T, acts: Vec<T>, leads: bool, brings: T) -> impl Iterator<Item = T> {
    let brings = leads.then_some(brings);
    std::iter::once(pressed).chain(acts).chain(brings)
}

static LINE: Mutex<Line<Does>> = Mutex::new(Line::new());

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

fn comes(app: &AppHandle, is_word: bool, does: Does) {
    held(&LINE).comes(is_word, does);
    let its = app.clone();
    let _ = app.run_on_main_thread(move || goes_on(&its));
}

/// The same at `at`.
pub(super) fn later(app: &AppHandle, at: Instant, does: impl FnOnce(&Turn<'_>) + Send + 'static) {
    comes_later(app, at, false, Box::new(does));
}

fn comes_later(app: &AppHandle, at: Instant, is_word: bool, does: Does) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep_until(at.into()).await;
        comes(&app, is_word, does);
    });
}

/// A window lost the keyboard: where it went is decided after whatever the windows
/// have to say now, as that is asked from another thread.
pub(super) fn decides(app: &AppHandle) {
    comes_later(app, Instant::now(), true, Box::new(whose::decides));
}

/// The same for what the system waits for, on the thread of the windows: it is done
/// by the time that this returns, and waits for no word. In the midst of a turn it is
/// a part of that.
pub fn at_once<T>(app: &AppHandle, does: impl FnOnce(&Turn<'_>) -> T) -> T {
    let turn = Turn { app };
    goes_on(app);
    if !begins() {
        return does(&turn);
    }
    {
        let _on = On;
        whose::decides(&turn);
    }
    goes_on(app);
    begins();
    let on = On;
    let came = takes(&turn, does);
    drop(on);
    goes_on(app);
    came
}

/// Whether one is begun by that: there is none on.
fn begins() -> bool {
    !std::mem::replace(&mut held(&LINE).is_on, true)
}

fn goes_on(app: &AppHandle) {
    let turn = Turn { app };
    while begins() {
        let on = On;
        whose::settles(&turn);
        let is_open = whose::is_open(app);
        drop(on);
        let next = held(&LINE).begins(is_open);
        let Some(does) = next else {
            return;
        };
        let _on = On;
        takes(&turn, does);
    }
}

fn takes<T>(turn: &Turn<'_>, does: impl FnOnce(&Turn<'_>) -> T) -> T {
    whose::settles(turn);
    let came = does(turn);
    whose::settles(turn);
    came
}
