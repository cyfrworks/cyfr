// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Before a home that is gone to by its link is said to be silent, to let this
//! device in no more, or not to take what its person signed for that, the account
//! is read.
//!
//! Such a home knows a device by its account alone, and one whose key is off that
//! hears little there, or nothing. So what is so of the account is said first, and
//! of the home only where the account lists this device still, or cannot be read.

use prima::identity::grammar::Home;

use super::{Act, Homes};
use crate::channel::Door;
use crate::outside::{Now, Steady};
use crate::routes::Route;
use crate::system::page::Note;

/// What came of a home, and is not said yet.
pub(super) enum HeldBack {
    /// It ended this device's connection, as one that it lets in no more.
    Ended,
    Came(Door),
}

/// A home that has not answered, and what is said of that after a while.
pub(super) struct Silence {
    /// Until when nothing is said.
    pub(super) until: Steady,
    pub(super) says: Note,
    pub(super) look: Look,
}

/// How far the account is read for a silence.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Look {
    Owed,
    Goes,
    /// It was read, or could not be. That it is read again holds nothing back.
    Done,
}

impl Homes {
    fn is_by_link(&self, at: usize) -> bool {
        matches!(self.homes[at].routes.by(), Route::Link(_))
    }

    /// Has the account read before anything is said of `home`, where that is gone
    /// to by its link. Whether what came of it is to be held back until then.
    pub(super) fn looks_first(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) -> bool {
        if !self.at(home).is_some_and(|at| self.is_by_link(at)) {
            return false;
        }
        self.check_account(now, acts);
        self.sign_in.is_checking()
    }

    /// What was held back is said, in the order it came. The account lists this
    /// device, or nobody can tell.
    pub(super) fn says_held_back(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self.sign_in.is_checking() {
            return;
        }
        let silences = self.homes.iter_mut().filter_map(|it| it.silence.as_mut());
        for it in silences.filter(|it| it.look == Look::Goes) {
            it.look = Look::Done;
        }
        for home in self.origins() {
            let Some(at) = self.at(&home) else {
                continue;
            };
            for held in std::mem::take(&mut self.homes[at].held_back) {
                match held {
                    HeldBack::Ended => self.ended_by(&home, now, acts),
                    HeldBack::Came(door) => self.came(&home, door, now, acts),
                }
            }
        }
        self.follow_rows(now, acts);
    }

    /// Whether it is time to say that the home at `at` does not answer.
    pub(super) fn is_silent(&self, at: usize, now: Now) -> bool {
        let silence = self.homes[at].silence.as_ref();
        silence.is_some_and(|it| now.steady >= it.until && !self.is_held_back(at, it))
    }

    /// Whether the account is to be read first, or is being read for it.
    pub(super) fn is_held_back(&self, at: usize, silence: &Silence) -> bool {
        let is_read_first = match silence.look {
            Look::Owed => true,
            Look::Goes => self.sign_in.is_checking(),
            Look::Done => false,
        };
        is_read_first && self.is_by_link(at)
    }

    /// The account is read once for each silence that is to be told of.
    pub(super) fn looks_into_silence(&mut self, now: Now, acts: &mut Vec<Act>) {
        let mut looks = false;
        for at in 0..self.homes.len() {
            if !self.is_by_link(at) {
                continue;
            }
            let silence = self.homes[at].silence.as_mut();
            let is_due = |it: &&mut Silence| now.steady >= it.until && it.look == Look::Owed;
            if let Some(silence) = silence.filter(is_due) {
                silence.look = Look::Goes;
                looks = true;
            }
        }
        if looks {
            self.check_account(now, acts);
        }
    }
}
