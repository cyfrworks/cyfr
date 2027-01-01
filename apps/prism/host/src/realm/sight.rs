// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The app that goes on once its person closed its window.
//!
//! Its page stays as it is, out of sight, and so do its homes: whatever is new is
//! told by a notice, and what asks of its person waits until they open the app.
//! It goes on for what it can tell them alone. With nobody signed in, or with no
//! home that let this device in, closing its window ends it, and so it does
//! where its person wants that.
//!
//! **Nobody finds out by chance that it goes on.** The first time, a page says so
//! before the window goes, and where the app is seen from then on.

use super::{Act, Homes, Opened};
use crate::bridge::FormEnd;
use crate::outside::Now;
use crate::system::page::{Page, Seen};

/// What the close of a window comes to that is the last there is, or the
/// application's.
#[derive(Debug)]
pub enum Closes {
    /// The program ends, as for whoever quits (`Homes::quits`).
    Ends,
    /// The window goes, and the app goes on without it.
    Unseen(Vec<Act>),
    /// It stays: something is asked or said first.
    Held(Vec<Act>),
}

impl Homes {
    /// Whether the app is to go on once its window is closed.
    pub(super) fn stays(&self) -> bool {
        !self.kept.ends
    }

    pub(super) fn turns_staying(&mut self) -> Vec<Act> {
        let mut acts = Vec::new();
        self.keeps(|kept| kept.ends = !kept.ends, &mut acts);
        acts
    }

    /// Whether there is anybody it could tell them of. Whoever is signed out has no
    /// home here.
    fn hears_of_a_home(&self) -> bool {
        self.homes.iter().any(|it| it.channel.is_let_in())
    }

    /// The person closes a window: the application's or, where that `is_own`, the
    /// host's with no application there. `seen` is where the app is found while it
    /// has none, or none where nobody would know of it.
    pub fn closes(&mut self, is_own: bool, seen: Option<Seen>, now: Now) -> Closes {
        let goes_on = self.stays() && self.hears_of_a_home();
        let Some(seen) = seen.filter(|_| goes_on) else {
            return Closes::Ends;
        };
        let mut acts = Vec::new();
        let says = self.surface.page(|page| matches!(page, Page::Stays { .. }));
        if let Some(page) = says {
            // They were told, and close it once more.
            self.close_page(page, FormEnd::Done, now, &mut acts);
            self.was_told_that_it_stays(now, &mut acts);
        } else if !is_own && self.surface.is_there() {
            return Closes::Held(acts);
        } else if !self.kept.told_stays
            && !self.surface.is_unmade()
            && let Some((page, shown)) = self.surface.page_first(Page::Stays { seen }, now.steady)
        {
            self.opened.insert(page, Opened::Stays);
            self.dismissed = false;
            self.surfaced(shown, now, &mut acts);
            self.tell(&mut acts);
            return Closes::Held(acts);
        } else {
            self.goes_out_of_sight(now, &mut acts);
        }
        self.tell(&mut acts);
        Closes::Unseen(acts)
    }

    /// The page that says so is closed: by its person, or as they are signed out,
    /// who have another before them then.
    pub(super) fn was_told_that_it_stays(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self.hears_of_a_home() {
            self.keeps(|kept| kept.told_stays = true, acts);
            self.goes_out_of_sight(now, acts);
        }
    }

    fn goes_out_of_sight(&mut self, now: Now, acts: &mut Vec<Act>) {
        if !std::mem::replace(&mut self.unseen, true) {
            acts.push(Act::HideMain);
        }
        let waits = self.surface.out_of_sight(true, now.steady);
        self.surfaced(waits, now, acts);
    }

    /// Its person opens the app again: by its picture or the Dock, by another start
    /// of it, by a notice, or by what only a window can show them.
    pub fn reopens(&mut self, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if std::mem::take(&mut self.unseen) {
            acts.push(Act::ShowMain);
            self.dismissed = false;
            acts.extend(self.on_surface(now, |surface| surface.out_of_sight(false, now.steady)));
            self.stay_seen(now, &mut acts);
        }
        acts
    }
}
