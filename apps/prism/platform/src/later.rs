// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is done by the loop that the windows' thread runs, and from nowhere
//! else. The window framework hands the thread nothing while something that it
//! called itself is still at work, and a menu is at work for as long as it is
//! open. Opened from here, it holds nothing back.

use std::cell::RefCell;
use std::collections::VecDeque;

thread_local! {
    static WAITING: RefCell<VecDeque<Box<dyn FnOnce()>>> = const { RefCell::new(VecDeque::new()) };
}

/// Has `does` done in the loop's next turn. It is called on the thread that has
/// the windows, and returns at once.
pub fn later(does: impl FnOnce() + 'static) {
    WAITING.with_borrow_mut(|waiting| waiting.push_back(Box::new(does)));
    crate::system::calls_back();
}

/// The loop's turn: what has waited longest is done.
pub(crate) fn goes_on() {
    let does = WAITING.with_borrow_mut(VecDeque::pop_front);
    if let Some(does) = does {
        does();
    }
}
