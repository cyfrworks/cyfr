// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What its person wrote in threads and did not send, as they leave.
//!
//! It is held in memory alone, so it is gone once they quit or sign out. The
//! first press of either is held back for that, and says what would go. The
//! next goes, or the page's own key does, once those words have been before
//! them. Nobody is kept in a program that cannot say it.

use super::{Act, Homes};
use crate::outside::{Millis, Now, Steady};
use crate::refusals::refused;
use crate::system::GUARD_MS;
use crate::system::page::{Leaving, Page};
use prima::{Class, GateRejection};

/// How long the page has to come. A surface that does not show it by then
/// holds nobody.
const COMES_MS: Millis = 3_000;

/// For how long what was said beside a form counts as said.
const STANDS_MS: Millis = 10_000;

/// What was held back, and since when.
#[derive(Clone, Copy)]
pub(super) struct Held {
    leaving: Leaving,
    /// The page that says so. None where a form stands, beside whose answers
    /// it was said.
    pub(super) page: Option<u64>,
    at: Steady,
}

impl Homes {
    /// The homes something is written for and not sent, by their names.
    fn unsent(&self) -> Vec<String> {
        let homes = self.homes.iter();
        let unsent = homes.filter(|it| it.draft.as_ref().is_some_and(|it| !it.is_empty()));
        unsent.map(|it| it.name.clone()).collect()
    }

    /// Whether anything is lost by leaving.
    pub fn is_unsent(&self) -> bool {
        !self.unsent().is_empty()
    }

    /// The person quits, by the program's menu or by closing the last window
    /// that is theirs to close.
    pub fn quits(&mut self, now: Now) -> Vec<Act> {
        self.asks_to_leave(Leaving::Quit, now)
    }

    /// The person signs out where nothing says what that drops.
    pub(super) fn asks_to_sign_out(&mut self, now: Now) -> Vec<Act> {
        self.asks_to_leave(Leaving::SignOut, now)
    }

    fn asks_to_leave(&mut self, leaving: Leaving, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if !self.holds_back(leaving, now, &mut acts) {
            self.leaves(leaving, now, &mut acts);
        }
        self.tell(&mut acts);
        acts
    }

    /// They leave, whatever is not sent.
    pub(super) fn leaves(&mut self, leaving: Leaving, now: Now, acts: &mut Vec<Act>) {
        if let Some(page) = self.leaving.take().and_then(|it| it.page) {
            self.close_page(page, crate::bridge::FormEnd::Done, now, acts);
        }
        match leaving {
            Leaving::Quit => acts.push(Act::Quit { failed: false }),
            Leaving::SignOut => acts.extend(self.sign_out(now)),
        }
    }

    /// Whether they stay for now, and are told what for.
    fn holds_back(&mut self, leaving: Leaving, now: Now, acts: &mut Vec<Act>) -> bool {
        let homes = self.unsent();
        if homes.is_empty() || self.surface.is_unmade() {
            return false;
        }
        let before = self.leaving;
        if let Some(held) = before.filter(|it| it.leaving == leaving) {
            let passed = now.steady.saturating_sub(held.at);
            match held.page {
                Some(page) => return !self.surface.stood(page, now.steady) && passed < COMES_MS,
                None if passed < STANDS_MS => return passed < GUARD_MS,
                None => {}
            }
        }
        let says = Page::Unsent { leaving, homes };
        let page = if let Some(page) = before.and_then(|it| it.page) {
            let shown = self.surface.replace_page(page, says, now.steady);
            self.surfaced(shown, now, acts);
            Some(page)
        } else if let Some((page, shown)) = self.surface.page_first(says, now.steady) {
            self.presented(page, shown, now, acts);
            Some(page)
        } else {
            let said = self.surface.says(unsent(leaving));
            self.surfaced(said.into_iter().collect(), now, acts);
            None
        };
        self.leaving = Some(Held {
            leaving,
            page,
            at: now.steady,
        });
        true
    }
}

/// The same where a form stands, which gives way to nothing.
fn unsent(leaving: Leaving) -> GateRejection {
    let message = match leaving {
        Leaving::Quit => {
            "You wrote something in a thread and did not send it. Quit once more, and it is gone."
        }
        Leaving::SignOut => {
            "You wrote something in a thread and did not send it. Sign out once more, and it is gone."
        }
    };
    refused(Class::Conflict, "unsent", message)
}
