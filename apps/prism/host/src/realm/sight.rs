// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The app that goes on once its person closed its window.
//!
//! Its page stays as it is, out of sight, and so do its homes: whatever is new is
//! told by a notice, and what asks of its person waits until they open the app.
//! Nobody else has its window come back, no home and no page, and its page has
//! nothing opened until then.
//!
//! It goes on for what it can tell them alone. With nobody signed in, or with no
//! home that let this device in, closing its window ends it.
//!
//! **Nobody has an app running that they do not know of.** It goes on by itself
//! only where it is seen without a window, and where nothing shows it its person
//! has to want that. Before the window goes for the first time a page says so, and
//! where the app is seen from then on, and again where that is nowhere any more.
//! Where it goes meanwhile what they saw it by, the window comes back.

use super::{Act, Calls, Homes, Opened};
use crate::bridge::FormEnd;
use crate::outside::{Millis, Now, Steady};
use crate::system::page::{Page, Seen};

/// How long what showed that the app runs is gone before its window comes back.
/// A panel that is started anew shows it again within seconds.
const GONE_MS: Millis = 10_000;

/// How the app stands that goes on without its window.
#[derive(Default)]
pub(super) struct Sight {
    is_out: bool,
    /// Where it is seen without one, by the system's word.
    at: Seen,
    /// Where its person took it to be as they closed it: as the page said that they
    /// read, or as it was then.
    told: Seen,
    /// Since when it is there no more.
    gone: Option<Steady>,
}

/// What the close of a window comes to that is the last there is, or the
/// application's.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Closes {
    /// The program ends, as for whoever quits (`Homes::quits`).
    Ends,
    /// It stays: something is asked or said first.
    Held,
    /// The app goes on out of sight, and the host has the windows go.
    Unseen,
    /// The same, and the host's own window goes as its person closes it, with what
    /// stood in it (`Homes::system_dismissed`).
    Closed,
}

impl Homes {
    /// Whether the app goes on without its window now.
    pub(super) fn is_unseen(&self) -> bool {
        self.sight.is_out
    }

    /// Whether the app is to go on once its window is closed: as its person wants
    /// it, and else where it is seen then.
    pub(super) fn stays(&self) -> bool {
        let is_seen = self.sight.at != Seen::Nowhere;
        self.kept.stays.unwrap_or(is_seen)
    }

    pub(super) fn turns_staying(&mut self) -> Vec<Act> {
        let (mut acts, stays) = (Vec::new(), !self.stays());
        self.keeps(|kept| kept.stays = Some(stays), &mut acts);
        acts
    }

    /// Whether there is anybody it could tell them of. Whoever is signed out has no
    /// home here.
    fn hears_of_a_home(&self) -> bool {
        self.homes.iter().any(|it| it.channel.is_let_in())
    }

    /// Whether its person has yet to be told that it goes on where it is seen now.
    /// Whoever knows that nothing shows it needs no word of what does.
    fn is_untold(&self) -> bool {
        match self.kept.told_stays {
            None => true,
            Some(Seen::Nowhere) => false,
            Some(_) => self.sight.at == Seen::Nowhere,
        }
    }

    /// The person closes a window: the application's or, where that `is_own`, the
    /// host's with no application there. The app is `seen` there without one.
    pub fn closes(&mut self, is_own: bool, seen: Seen, now: Now) -> (Closes, Vec<Act>) {
        self.sight.at = seen;
        if !self.stays() || !self.hears_of_a_home() {
            let acts = self.quits(now);
            let ends = acts.iter().any(|it| matches!(it, Act::Quit { .. }));
            return (if ends { Closes::Ends } else { Closes::Held }, acts);
        }
        let mut acts = Vec::new();
        let mut closes = Closes::Unseen;
        let says = self.surface.page(|page| matches!(page, Page::Stays { .. }));
        if let Some(page) = says {
            // They were told, and close it once more.
            self.close_page(page, FormEnd::Done, now, &mut acts);
            self.was_told_that_it_stays(now, &mut acts);
        } else if !is_own && self.surface.is_there() {
            closes = Closes::Held;
        } else if self.is_untold()
            && !self.surface.is_unmade()
            && let Some((page, shown)) = self.surface.page_first(Page::Stays { seen }, now.steady)
        {
            self.sight.told = seen;
            self.presented((page, Opened::Stays), shown, now, &mut acts);
            closes = Closes::Held;
        } else {
            if let Some(instance) = self.surface.instance().filter(|_| is_own) {
                closes = Closes::Closed;
                acts.extend(self.system_dismissed(instance, now));
            }
            self.sight.told = seen;
            self.goes_out_of_sight(now, &mut acts);
        }
        self.tell(&mut acts);
        (closes, acts)
    }

    /// The page that says so is closed: by its person, or as they are signed out,
    /// who have another before them then. What came behind it stands in its window
    /// by now, and waits as the rest. A card called them while they sat here.
    pub(super) fn was_told_that_it_stays(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self.hears_of_a_home() {
            let told = self.sight.told;
            self.keeps(|kept| kept.told_stays = Some(told), acts);
            self.goes_out_of_sight(now, acts);
            let waits = self.surface.owned_anew(now.steady);
            self.surfaced(waits, now, acts);
            if self.called == Some(Calls::Card) {
                acts.extend(self.came_not(now));
            }
        }
    }

    fn goes_out_of_sight(&mut self, now: Now, acts: &mut Vec<Act>) {
        if !std::mem::replace(&mut self.sight.is_out, true) {
            acts.push(Act::HideMain);
        }
        let waits = self.surface.out_of_sight(true, now.steady);
        self.surfaced(waits, now, acts);
    }

    /// The app is `seen` there without a window, by the system's word of now. It is
    /// asked again and again while there is none. Where it is not seen any more as
    /// its person was told, the window comes back after a while. A desktop may take
    /// its panel away while it is locked.
    pub fn is_seen(&mut self, seen: Seen, now: Now) -> Vec<Act> {
        self.sight.at = seen;
        let is_as_told = [seen, Seen::Nowhere].contains(&self.sight.told);
        if !self.is_unseen() || is_as_told || !self.stands.is_open() {
            self.sight.gone = None;
            return Vec::new();
        }
        let since = *self.sight.gone.get_or_insert(now.steady);
        if now.steady < since + GONE_MS {
            return Vec::new();
        }
        self.reopens(now)
    }

    /// Its person opens the app again: by its picture or the Dock, by another start
    /// of it, or by a notice.
    pub fn reopens(&mut self, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if std::mem::take(&mut self.sight.is_out) {
            self.sight.gone = None;
            acts.push(Act::ShowMain);
            self.dismissed = false;
            acts.extend(self.on_surface(now, |surface| surface.out_of_sight(false, now.steady)));
            self.stay_seen(now, &mut acts);
        }
        acts
    }
}
